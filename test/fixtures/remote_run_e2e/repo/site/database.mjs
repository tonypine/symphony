// The site's database, as the run names it (DATABASE_URL): one query over Postgres's own protocol, with no package.
// Symphony starts the service open to the app, so there is no password to send.
import { connect } from "node:net";

function message(type, body) {
  const head = Buffer.alloc(type ? 5 : 4);
  if (type) head.write(type);
  head.writeInt32BE(body.length + 4, type ? 1 : 0);
  return Buffer.concat([head, body]);
}

function startup(user, database) {
  const version = Buffer.alloc(4);
  version.writeInt32BE(196608);
  return message("", Buffer.concat([version, Buffer.from(`user\0${user}\0database\0${database}\0\0`)]));
}

// The first column of each row, as text.
function firstColumn(row) {
  const length = row.readInt32BE(2);
  return length < 0 ? null : row.subarray(6, 6 + length).toString();
}

export function query(sql) {
  const url = new URL(process.env.DATABASE_URL);
  const user = decodeURIComponent(url.username) || "postgres";
  const socket = connect(Number(url.port || 5432), url.hostname);

  return new Promise((resolve, reject) => {
    const rows = [];
    let asked = false;
    let received = Buffer.alloc(0);
    const end = (settle, value) => { socket.destroy(); settle(value); };

    socket.setTimeout(10_000, () => end(reject, new Error("the database did not answer")));
    socket.on("error", (error) => end(reject, error));
    socket.on("close", () => reject(new Error("the database closed the connection")));
    socket.on("connect", () => socket.write(startup(user, url.pathname.slice(1) || user)));
    socket.on("data", (data) => {
      received = Buffer.concat([received, data]);
      while (received.length >= 5 && received.length > received.readInt32BE(1)) {
        const size = received.readInt32BE(1) + 1;
        const type = String.fromCharCode(received[0]);
        const body = received.subarray(5, size);
        received = received.subarray(size);

        if (type === "E") return end(reject, new Error(body.toString().replaceAll("\0", " ")));
        if (type === "R" && body.readInt32BE(0) !== 0) return end(reject, new Error("the database asks for a password"));
        if (type === "D") rows.push(firstColumn(body));
        if (type === "Z" && asked) return end(resolve, rows);
        if (type === "Z") {
          asked = true;
          socket.write(message("Q", Buffer.from(`${sql}\0`)));
        }
      }
    });
  });
}
