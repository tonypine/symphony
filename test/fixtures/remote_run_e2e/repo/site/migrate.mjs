// The site's table and its one row, put in the database before the site starts.
import { query } from "./database.mjs";

await query("create table if not exists greetings (id int primary key, greeting text not null)");
await query("insert into greetings values (1, 'Hello from the database') on conflict (id) do nothing");
