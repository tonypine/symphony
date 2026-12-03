/* Repos page and Infrastructure: a working bench. Shape and behaviour live here; tokens come from the catalog. */
(function () {
  "use strict";
  const $ = (s, r) => (r || document).querySelector(s);
  const esc = (s) => String(s == null ? "" : s).replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
  const INNER = 'style="stroke:var(--glyph-inner,#fff)"';
  const INNER_FILL = 'style="fill:var(--glyph-inner,#fff)"';
  const I = {
    home: '<path d="M2.5 7.5 8 2.8l5.5 4.7v6H9.9V9.8H6.1v3.7H2.5z"/>',
    journal: '<rect x="3" y="2" width="10" height="12" rx="1.5"/><path d="M5.8 5.5h4.4M5.8 8h4.4M5.8 10.5h2.6"/>',
    grid: '<rect x="2.5" y="2.5" width="4.5" height="4.5" rx="1"/><rect x="9" y="2.5" width="4.5" height="4.5" rx="1"/><rect x="2.5" y="9" width="4.5" height="4.5" rx="1"/><rect x="9" y="9" width="4.5" height="4.5" rx="1"/>',
    chart: '<path d="M2.5 13.5h11"/><path d="m3 10.5 3.2-3.6 2.6 2.2L13 4"/>',
    factory: '<path d="M2.5 13.5V7l3.5 2V7l3.5 2V3.5h3v10z"/><path d="M5 11.2h1.2M8.2 11.2h1.2"/>',
    wrench: '<path d="M10.8 2.2a3.3 3.3 0 0 0-3 4.6L2.6 12a1 1 0 0 0 1.4 1.4l5.2-5.2a3.3 3.3 0 0 0 4.6-3l-2 1.9-1.9-.5-.5-1.9z"/>',
    pulse: '<path d="M1.8 8.5h2.7l1.6-4 2.6 8 1.7-4h3.8"/>',
    sidebar: '<rect x="2" y="3" width="12" height="10" rx="1.5"/><path d="M6 3v10"/>',
    problem: '<path d="M8 1.6 15.2 14.2H.8z" fill="currentColor" stroke="none"/><path d="M8 6v3.6" ' + INNER + '/><circle cx="8" cy="11.8" r=".8" stroke="none" ' + INNER_FILL + "/>",
    done: '<circle cx="8" cy="8" r="7" fill="currentColor" stroke="none"/><path d="m5 8.2 2 2 4-4.4" ' + INNER + "/>",
    working: '<circle cx="8" cy="8" r="6" stroke-dasharray="2 2.2"/><circle cx="8" cy="8" r="2.4" fill="currentColor" stroke="none"/>',
    idle: '<circle cx="8" cy="8" r="6.3"/><path d="M6.5 5.8v4.4M9.5 5.8v4.4"/>',
    clock: '<circle cx="8" cy="8" r="6.3"/><path d="M8 4.5V8l2.5 1.5"/>',
    updown: '<path d="m5 6 3-3 3 3M5 10l3 3 3-3"/>',
    close: '<path d="m4 4 8 8M12 4l-8 8"/>',
    search: '<circle cx="7" cy="7" r="4.5"/><path d="m10.5 10.5 3.5 3.5"/>',
    repo: '<path d="M2.5 5 8 2l5.5 3L8 8z"/><path d="m2.5 8 5.5 3 5.5-3M2.5 11l5.5 3 5.5-3"/>',
    cloud: '<path d="M4.6 12.5a2.9 2.9 0 0 1-.4-5.8 4 4 0 0 1 7.7 1 2.4 2.4 0 0 1-.3 4.8z"/>',
    gear: '<circle cx="8" cy="8" r="2.2"/><path d="M8 1.5v2M8 12.5v2M1.5 8h2M12.5 8h2M3.4 3.4l1.4 1.4M11.2 11.2l1.4 1.4M3.4 12.6l1.4-1.4M11.2 4.8l1.4-1.4"/>',
    check: '<path d="m3.5 8.5 3 3 6-7"/>',
    lock: '<rect x="3.5" y="7" width="9" height="7" rx="1.5"/><path d="M5.5 7V5a2.5 2.5 0 0 1 5 0v2"/>',
    doc: '<path d="M4 1.8h5l3 3V14.2H4z"/><path d="M9 1.8V5h3M6 8h4M6 10.5h4"/>',
    tray: '<path d="M2 9.5 3.8 3h8.4L14 9.5V13H2z"/><path d="M2 9.5h3.5l1 1.5h3l1-1.5H14"/>',
    refresh: '<path d="M13 2v2.8h-2.8"/><path d="M12.9 4.6A5.5 5.5 0 1 0 13.5 8"/>',
    plus: '<path d="M8 3v10M3 8h10"/>',
    play: '<path d="M5 3.2v9.6L12.5 8z" fill="currentColor" stroke="none"/>',
    left: '<path d="m10 3-5 5 5 5"/>', right: '<path d="m6 3 5 5-5 5"/>',
    "run-start": '<path d="M5 3.2v9.6L12.5 8z" fill="currentColor" stroke="none"/>',
    bell: '<path d="M4 11V7a4 4 0 0 1 8 0v4l1 1.5H3z"/><path d="M6.5 13.5a1.5 1.5 0 0 0 3 0"/>',
    key: '<circle cx="5.5" cy="10.5" r="3"/><path d="m7.7 8.3 5.8-5.8M11 5l2 2M9 7l1.5 1.5"/>',
    server: '<rect x="2.5" y="2.5" width="11" height="4.5" rx="1.2"/><rect x="2.5" y="9" width="11" height="4.5" rx="1.2"/><path d="M5 4.8h.01M5 11.3h.01"/>',
    db: '<ellipse cx="8" cy="4" rx="5" ry="2"/><path d="M3 4v8c0 1.1 2.2 2 5 2s5-.9 5-2V4"/><path d="M3 8c0 1.1 2.2 2 5 2s5-.9 5-2"/>',
    globe: '<circle cx="8" cy="8" r="6"/><path d="M2 8h12M8 2c2 2 2 10 0 12M8 2c-2 2-2 10 0 12"/>',
    box: '<path d="M2.5 5 8 2.2 13.5 5v6L8 13.8 2.5 11z"/><path d="M2.5 5 8 7.8 13.5 5M8 7.8v6"/>',
    bolt: '<path d="M9 1.5 3.5 9H8l-1 5.5L12.5 7H8z"/>',
    shield: '<path d="M8 1.8 13 4v4c0 3-2.2 5.3-5 6.2C5.2 13.3 3 11 3 8V4z"/>',
    code: '<path d="m5 5-3 3 3 3M11 5l3 3-3 3M9.3 3 6.7 13"/>',
    layers: '<path d="M2.5 5.5 8 2.5l5.5 3L8 8.5z"/><path d="m2.5 8.5 5.5 3 5.5-3"/>',
    link: '<path d="M6.5 9.5a3 3 0 0 0 4.2 0l2-2a3 3 0 0 0-4.2-4.2l-.8.8"/><path d="M9.5 6.5a3 3 0 0 0-4.2 0l-2 2a3 3 0 0 0 4.2 4.2l.8-.8"/>',
    external: '<path d="M6.5 3H3v10h10V9.5"/><path d="M9 3h4v4M13 3 7.5 8.5"/>',
    pause: '<path d="M5.5 3.5v9M10.5 3.5v9"/>',
    camera: '<path d="M2.5 5.5h2.7l1-1.5h3.6l1 1.5h2.7v7h-11z"/><circle cx="8" cy="9" r="2.2"/>',
    info: '<circle cx="8" cy="8" r="6.3"/><path d="M8 7.2v4"/><circle cx="8" cy="5" r=".7" fill="currentColor" stroke="none"/>',
    arrow: '<path d="M3 8h10M9 4l4 4-4 4"/>',
    minus: '<path d="M3 8h10"/>',
    more: '<circle cx="3.5" cy="8" r="1.2" fill="currentColor" stroke="none"/><circle cx="8" cy="8" r="1.2" fill="currentColor" stroke="none"/><circle cx="12.5" cy="8" r="1.2" fill="currentColor" stroke="none"/>',
  };
  const icon = (n, c) => '<svg class="glyph' + (c ? " " + c : "") + '" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">' + (I[n] || I.info) + "</svg>";
  const btn = (label, o) => { o = o || {}; return '<button type="button" class="btn ' + (o.variant === "primary" ? "btn-primary" : o.variant === "quiet" ? "btn-quiet" : o.variant === "destructive" ? "btn-destructive" : "") + " sz-" + (o.size || "md") + '"' + (o.disabled ? ' aria-disabled="true"' : "") + (o.set ? ' data-set="' + esc(o.set) + '"' : "") + (o.act ? ' data-act="' + esc(o.act) + '"' : "") + ">" + (o.glyph ? icon(o.glyph) : "") + esc(label) + "</button>"; };
  const iconBtn = (g, label, o) => '<button type="button" class="icon-btn sz-' + ((o && o.size) || "md") + '" aria-label="' + esc(label) + '" title="' + esc(label) + '"' + (o && o.disabled ? ' aria-disabled="true"' : "") + (o && o.set ? ' data-set="' + esc(o.set) + '"' : "") + ">" + icon(g) + "</button>";
  const dot = (role, live) => '<span class="dot role-' + role + (live ? " live" : "") + '"></span>';
  const sw = (on, set, o) => '<span class="switch" role="switch" tabindex="0" aria-checked="' + !!on + '"' + (o && o.disabled ? ' aria-disabled="true"' : "") + (set ? ' data-set="' + esc(set) + '"' : "") + "></span>";
  const pop = (value, o) => '<button type="button" class="popup sz-sm' + (o && o.mono ? " mono" : "") + '" aria-haspopup="listbox"' + (o && o.set ? ' data-set="' + esc(o.set) + '"' : "") + '><span class="popup-label">' + (o && o.label ? "<span>" + esc(o.label) + "</span>" : "") + "<span>" + esc(value) + "</span></span>" + icon("updown", "chev") + "</button>";
  const field = (value, o) => '<div class="field sz-sm' + (o && o.cls ? " " + o.cls : "") + '"' + (o && o.width ? ' style="width:' + o.width + 'px"' : "") + '><div class="input' + (o && o.mono ? " mono" : "") + '">' + (o && o.glyph ? icon(o.glyph) : "") + '<input type="' + ((o && o.type) || "text") + '" value="' + esc(value) + '" placeholder="' + esc((o && o.placeholder) || "") + '" aria-label="' + esc((o && o.label) || "") + '">' + (o && o.trail ? '<span class="trail">' + esc(o.trail) + "</span>" : "") + "</div></div>";
  const situation = (role, word, cause, o) => '<div class="situation role-' + role + (o && o.lg ? " situation-lg" : "") + '">' + icon(role === "done" ? "done" : role === "problem" ? "problem" : role === "working" ? "working" : role === "you" ? "clock" : "idle") + '<span class="word">' + esc(word) + "</span>" + (cause ? '<span class="cause">' + esc(cause) + "</span>" : "") + (o && o.waits ? '<span class="waits">' + esc(o.waits) + "</span>" : "") + (o && o.age ? '<span class="age">' + esc(o.age) + "</span>" : "") + "</div>";
  const kv = (rows) => '<dl class="kv">' + rows.filter((r) => r[1] !== "" && r[1] != null).map((r) => "<dt>" + esc(r[0]) + "</dt><dd>" + r[1] + "</dd>").join("") + "</dl>";

  /* ---------- Settings group and row, as the Swift SettingsGroup / SettingsRow ---------- */
  const group = (title, rows, o) => '<section class="sg">' + (title ? '<header class="sg-head"><h3>' + esc(title) + "</h3>" + (o && o.action ? '<span class="grow"></span>' + o.action : "") + "</header>" : "") + '<div class="sg-body">' + rows.join("") + "</div>" + (o && o.foot ? '<p class="sg-foot">' + o.foot + "</p>" : "") + "</section>";
  const row = (label, control, o) => '<div class="sr' + (o && o.cls ? " " + o.cls : "") + (o && o.error ? " has-error" : "") + '"><div class="sr-label"><span>' + esc(label) + "</span>" + (o && o.help ? '<small>' + esc(o.help) + "</small>" : "") + (o && o.error ? '<small class="err">' + esc(o.error) + "</small>" : "") + '</div><div class="sr-control">' + control + "</div></div>";
  const line = (html) => '<div class="sr sr-line">' + html + "</div>";
  const text = (s, cls) => '<span class="t' + (cls ? " " + cls : "") + '">' + esc(s) + "</span>";
  const mono = (s) => '<span class="mono">' + esc(s) + "</span>";

  /* ---------- Fixtures ---------- */
  const PROVIDER_KINDS = {
    magalu: { name: "Magalu Cloud", glyph: "cloud", regions: ["br-se1 · São Paulo", "br-ne1 · Fortaleza"], can: { dns: false, snapshots: true, volumes: true, cloudInit: true, objectStorage: true, firewall: true }, from: "R$ 103", currency: "BRL", tofu: "magalucloud/mgc", hint: "Terraform provider by Magalu" },
    locaweb: { name: "Locaweb Cloud", glyph: "cloud", regions: ["São Paulo A", "São Paulo B"], can: { dns: false, snapshots: true, volumes: true, cloudInit: true, objectStorage: true, firewall: true }, from: "R$ 115", currency: "BRL", tofu: "cloudstack/cloudstack", hint: "Community CloudStack provider" },
    lightsail: { name: "AWS Lightsail", glyph: "cloud", regions: ["sa-east-1 · São Paulo"], can: { dns: true, snapshots: true, volumes: true, cloudInit: true, objectStorage: true, firewall: true }, from: "R$ 150", currency: "USD, invoiced in BRL", tofu: "hashicorp/aws", hint: "Terraform provider by AWS" },
    vultr: { name: "Vultr", glyph: "cloud", regions: ["sao · São Paulo", "ewr · New Jersey"], can: { dns: true, snapshots: true, volumes: true, cloudInit: true, objectStorage: true, firewall: true }, from: "R$ 200", currency: "USD + IOF", tofu: "vultr/vultr", hint: "Terraform provider by Vultr" },
    hetzner: { name: "Hetzner", glyph: "cloud", regions: ["fsn1 · Falkenstein", "nbg1 · Nuremberg", "ash · Ashburn"], can: { dns: true, snapshots: true, volumes: true, cloudInit: true, objectStorage: true, firewall: true }, from: "R$ 95", currency: "EUR + IOF", tofu: "hetznercloud/hcloud", hint: "Terraform provider by Hetzner" },
    ssh: { name: "Plain server", glyph: "server", regions: ["Wherever it is"], can: { dns: false, snapshots: false, volumes: false, cloudInit: false, objectStorage: false, firewall: false }, from: "R$ 0", currency: "yours already", tofu: "none · SSH only", hint: "A machine you already have" },
  };
  const CAPS = [["dns", "DNS"], ["snapshots", "Snapshots"], ["volumes", "Block storage"], ["cloudInit", "cloud-init"], ["firewall", "Firewall"], ["objectStorage", "Object storage"]];

  const POOL = [
    { id: "magalu-main", kind: "magalu", name: "Magalu Cloud", region: "br-se1 · São Paulo", state: "done", status: "Available", fact: "2 hosts · 5 projects", key: "mgc_••••••••3f9a", checked: "today 09:12", hosts: ["br-se1-a", "br-se1-b"] },
    { id: "hetzner-eu", kind: "hetzner", name: "Hetzner", region: "fsn1 · Falkenstein", state: "problem", status: "Key rejected · 3 h", fact: "1 host · 1 project", key: "hc_••••••••b2e1", checked: "3 h ago, refused", hosts: ["fsn1-a"], error: "The API answered 401 at 06:40. Runs on fsn1-a keep working; Symphony cannot change it until the key is replaced." },
    { id: "lightsail", kind: "lightsail", name: "AWS Lightsail", region: "sa-east-1 · São Paulo", state: "idle", status: "Not in use", fact: "", key: "AKIA••••••••Q7LM", checked: "yesterday 18:02", hosts: [] },
  ];
  const HOSTS = {
    "br-se1-a": { provider: "magalu-main", size: "BV2-4-40 · 2 vCPU · 4 GB", region: "br-se1", projects: ["web-shop", "docs-site"], mem: 41, disk: 28, price: "R$ 103/mo", up: "41 days" },
    "br-se1-b": { provider: "magalu-main", size: "BV4-8-100 · 4 vCPU · 8 GB", region: "br-se1", projects: ["symphony-hub", "mail-relay"], mem: 67, disk: 44, price: "R$ 220/mo", up: "12 days" },
    "fsn1-a": { provider: "hetzner-eu", size: "CX22 · 2 vCPU · 4 GB", region: "fsn1", projects: ["legacy-blog"], mem: 22, disk: 15, price: "€ 4,35/mo", up: "210 days" },
  };
  const SIZES = [{ id: "s", name: "Small", spec: "2 vCPU · 4 GB · 40 GB", price: "R$ 103/mo", fits: "3–5 small projects" }, { id: "m", name: "Medium", spec: "4 vCPU · 8 GB · 100 GB", price: "R$ 220/mo", fits: "6–10 projects" }, { id: "l", name: "Large", spec: "8 vCPU · 16 GB · 200 GB", price: "R$ 440/mo", fits: "a busy one" }];
  const SERVICES = [
    { id: "api", name: "API", glyph: "bolt", what: "Node, from the Dockerfile", on: true, opts: [["Port", "3000"], ["Health", "/healthz"]] },
    { id: "postgres", name: "Postgres", glyph: "db", what: "One database and role on the host’s Postgres", on: true, opts: [["Version", "16"], ["Backups", "nightly"]] },
    { id: "static", name: "Static site", glyph: "globe", what: "React build served by Caddy", on: true, opts: [["Build dir", "client/dist"]] },
    { id: "worker", name: "Worker", glyph: "layers", what: "Same image, another command", on: false, opts: [["Command", "node worker.js"]] },
    { id: "redis", name: "Redis", glyph: "box", what: "Later", on: false, later: true, opts: [] },
  ];

  const REPOS = [
    { key: "web-shop", name: "web-shop", github: "tonypine/web-shop", path: "~/repos/web-shop", branch: "main", team: "Tonypine", project: "Web Shop", labels: "symphony", running: 2, queue: 4, state: "done", status: "Flowing · 2 working", infra: "healthy", host: "br-se1-a", provider: "magalu-main", domain: "shop.tonypine.dev", envs: ["staging", "production"], version: "v42 · 7c1e9a0", deployed: "today 14:02" },
    { key: "billing-api", name: "billing-api", github: "tonypine/billing-api", path: "~/repos/billing-api", branch: "main", team: "Tonypine", project: "Billing", labels: "symphony", running: 0, queue: 2, state: "you", status: "No infrastructure", infra: "none", domain: "", envs: [] },
    { key: "symphony-hub", name: "symphony-hub", github: "tonypine/symphony-hub", path: "~/repos/symphony-hub", branch: "main", team: "Tonypine", project: "Job Search Hub", labels: "symphony, hub", running: 1, queue: 7, state: "problem", status: "Deploy failed · 24 min", infra: "failed", host: "br-se1-b", provider: "magalu-main", domain: "hub.tonypine.dev", envs: ["staging", "production"], version: "v118 · 2bb04d1 (rolled back to v117)", deployed: "24 min ago" },
    { key: "docs-site", name: "docs-site", github: "tonypine/docs-site", path: "~/repos/docs-site", branch: "main", team: "Tonypine", project: "Docs", labels: "symphony", running: 0, queue: 0, state: "idle", status: "Paused by you · 3 days", infra: "healthy", host: "br-se1-a", provider: "magalu-main", domain: "docs.tonypine.dev", envs: ["production"], version: "v9 · e01c77d", deployed: "5 days ago" },
  ];
  const SECTIONS = [["source", "Source", "repo"], ["linear", "Linear", "journal"], ["workflow", "Workflow", "doc"], ["review", "Review", "shield"], ["infra", "Infrastructure", "cloud"]];
  const INFRA_STATES = [["none", "No infrastructure"], ["provider", "Choosing a provider"], ["host", "Choosing a host"], ["shape", "Describing the shape"], ["provisioning", "Provisioning"], ["healthy", "Healthy"], ["failed", "Deploy failed"]];
  const SETTINGS_SECTIONS = [["symphony", "Symphony", "gear"], ["notifications", "Notifications", "bell"], ["updates", "Updates", "arrow"], ["agents", "Agents", "pulse"], ["tickets", "Tickets", "doc"], ["connections", "GitHub and Linear", "link"], ["review", "Review and QA", "shield"], ["infrastructure", "Infrastructure", "cloud"], ["records", "Records", "tray"], ["environment", "Environment", "key"]];

  /* ---------- State ---------- */
  const S = { page: "repos", repo: "billing-api", section: "infra", infra: "", draft: { provider: "magalu-main", host: "br-se1-a", newHost: false, size: "s", services: { api: true, postgres: true, static: true, worker: false, redis: false }, domain: "billing.tonypine.dev", staging: true, production: true, blueGreen: true, backups: true }, provisioned: 0, pool: "pool", poolSel: "magalu-main", addKind: "magalu", settingsSection: "infrastructure", navHover: "" };
  const repo = () => REPOS.find((r) => r.key === S.repo);
  const infraOf = (r) => (S.infra && r.key === S.repo ? S.infra : r.infra);

  /* ---------- Window chrome ---------- */
  const DEST = [{ id: "home", label: "Home", glyph: "home", count: 2, role: "you" }, { id: "journal", label: "Journal", glyph: "journal" }, { id: "work", label: "Work", glyph: "grid" }, { id: "insights", label: "Insights", glyph: "chart" },
    { id: "factory", label: "Factory", glyph: "factory", count: 1, role: "problem", children: [["setup", "Setup", "wrench"], ["repos", "Repos", "repo"], ["runs", "Runs", "run-start"], ["providers", "Providers", "cloud"], ["diagnostics", "Diagnostics", "pulse"], ["settings", "Settings", "gear"]] }];
  function navRow(id, label, glyph, child, count, role) {
    const here = S.page === id;
    return '<button type="button" class="nav-row' + (child ? " child" : "") + '"' + (here ? ' aria-current="page"' : "") + (id === "repos" || id === "settings" ? ' data-set="page=' + id + '"' : "") + ">" + icon(glyph) + '<span class="label">' + esc(label) + "</span>" + (count ? '<span class="count role-' + role + '">' + count + "</span>" : "") + "</button>";
  }
  const sidebar = () => '<aside class="win-side" aria-label="Destinations"><div class="win-lights" aria-hidden="true"><i></i><i></i><i></i></div><nav class="win-nav">' + DEST.map((d) => navRow(d.id, d.label, d.glyph, false, d.count, d.role) + (d.children ? d.children.map((c) => navRow(c[0], c[1], c[2], true)).join("") : "")).join("") + "</nav></aside>";
  const toolbar = (crumbs) => '<header class="win-bar" role="toolbar" aria-label="Window">' + iconBtn("sidebar", "Hide the sidebar") + '<span class="nav-pair">' + iconBtn("left", "Back") + iconBtn("right", "Forward", { disabled: true }) + '</span><span class="sep"></span><nav class="win-crumbs" aria-label="Where you are">' + crumbs + '</nav><span class="grow"></span><div class="field sz-sm win-search"><div class="input search">' + icon("search") + '<input type="search" aria-label="Find a ticket" placeholder="Find a ticket"></div></div><span class="with-count">' + iconBtn("tray", "Inbox") + '<span class="count role-you">2</span></span>' + iconBtn("refresh", "Refresh") + "</header>";
  const status = () => '<footer class="win-status"><button type="button" class="dispatch">' + dot("done", true) + "<span>Dispatch on</span></button><span class=\"sep\"></span><span>3 in progress</span><span>13 in the queue</span><span>2 need you</span><span class=\"grow\"></span><span class=\"build\">Symphony 0.0.1.1062</span><span class=\"dot-label\">" + dot("done") + "<span>Connected</span></span></footer>";

  /* ---------- Repos page ---------- */
  function repoCard(r) {
    const inf = infraOf(r);
    const role = inf === "none" ? "you" : inf === "failed" ? "problem" : r.state;
    const st = inf === "none" ? "No infrastructure" : inf === "failed" ? "Deploy failed · 24 min" : inf === "provisioning" ? "Provisioning…" : ["provider", "host", "shape"].indexOf(inf) >= 0 ? "Setting up infrastructure" : r.status;
    return '<button type="button" class="ini-item list-card"' + (r.key === S.repo ? ' aria-selected="true"' : "") + ' data-set="repo=' + r.key + '"><span class="top"><span class="ident">' + esc(r.name) + '</span><span class="n">' + (r.running ? r.running + " working" : r.queue ? r.queue + " queued" : "") + '</span></span><span class="legend"><span>' + dot(role, role === "done" && r.running > 0 || inf === "provisioning") + esc(st) + "</span></span></button>";
  }
  function repoList() {
    return '<aside class="rp-list"><div class="ini-list">' + REPOS.map(repoCard).join("") + '</div><div class="rp-add">' + btn("Add Repo…", { glyph: "plus", size: "sm" }) + "</div></aside>";
  }
  function sectionMenu() {
    const r = repo();
    const inf = infraOf(r);
    return '<nav class="rp-sections" aria-label="Sections">' + SECTIONS.map((s) => '<button type="button" class="nav-row"' + (S.section === s[0] ? ' aria-current="page"' : "") + ' data-set="section=' + s[0] + '">' + icon(s[2]) + '<span class="label">' + esc(s[1]) + "</span>" + (s[0] === "infra" && inf === "none" ? '<span class="count role-you">1</span>' : s[0] === "infra" && inf === "failed" ? '<span class="count role-problem">1</span>' : "") + "</button>").join("") + "</nav>";
  }
  const editBtn = () => btn("Edit…", { size: "sm" });
  function sourceSection(r) {
    return group("Source", [row("Kind", text("GitHub")), row("Repository", mono(r.github) + " " + iconBtn("external", "Open on GitHub", { size: "sm" })), row("Local clone", mono(r.path) + " " + btn("Reveal", { size: "sm", variant: "quiet" })), row("Base branch", mono(r.branch))], { action: editBtn() }) +
      group("Clone", [row("Workspaces", text("3 under ~/Symphony/workspaces/" + r.name)), row("Remove clone", btn("Remove Clone…", { size: "sm", variant: "destructive" }), { help: "Open workspaces are kept" })]);
  }
  function linearSection(r) {
    return group("Linear routing", [row("Team", text(r.team)), row("Project", text(r.project)), row("Picks tickets with", '<span class="chips">' + r.labels.split(", ").map((l) => '<span class="chip chip-label">' + esc(l) + "</span>").join("") + "</span>"), row("Assigned to", text("Tony Pine")), row("States", text("Todo → In Progress → In Review → Done"))], { action: editBtn() });
  }
  function workflowSection(r) {
    return group("WORKFLOW.md", [row("File", mono(r.path + "/WORKFLOW.md") + " " + btn("Preview", { size: "sm", variant: "quiet" })), row("Last read", text("today 13:58")), row("Hooks", text("pre-push, post-merge"))], { action: editBtn() }) +
      group("Activity", r.running ? [line('<span class="act">' + dot("working", true) + "<b>TP-1621</b><span>Implementation · 14 min</span><span class=\"grow\"></span>" + btn("Stop", { size: "sm", variant: "quiet" }) + "</span>"), line('<span class="act">' + dot("working", true) + "<b>TP-1619</b><span>QA · 3 min</span><span class=\"grow\"></span>" + btn("Stop", { size: "sm", variant: "quiet" }) + "</span>")] : [line(text("Nothing running", "quiet"))]);
  }
  function reviewSection() {
    return group("Review", [row("Manual review", sw(false), { help: "Every PR waits for you before it merges" }), row("Auto-merge", sw(true)), row("Required checks", text("CI, Coverage, Dialyzer")), row("QA pass", sw(true), { help: "On a macOS VM before merge" })], { action: editBtn() });
  }

  /* ---------- Infrastructure section ---------- */
  const STEPS = [["provider", "Provider"], ["host", "Host"], ["shape", "Shape"]];
  function stepper(at) {
    const i = STEPS.findIndex((s) => s[0] === at);
    return '<ol class="steps rp-steps">' + STEPS.map((s, n) => '<li class="step ' + (n < i ? "passed role-done" : n === i ? "current role-working" : "pending") + '"><span class="name">' + (n < i ? icon("check") : "") + esc(s[1]) + '</span><span class="bar"></span><span class="state">' + (n < i ? "Chosen" : n === i ? "Now" : "Next") + "</span></li>").join("") + "</ol>";
  }
  const foot = (back, next) => '<div class="rp-foot">' + (back ? btn("Back", { set: "infra=" + back, variant: "quiet" }) : btn("Cancel", { set: "infra=none", variant: "quiet" })) + '<span class="grow"></span>' + next + "</div>";

  function infraNone() {
    return '<div class="rp-empty"><div class="empty"><span class="glyph-wrap">' + icon("cloud") + '</span><h3>No infrastructure</h3><p>Pick a provider from your pool and describe the shape; Symphony provisions it and keeps it healthy.</p>' + btn("Set Up Infrastructure", { variant: "primary", set: "infra=provider", glyph: "plus" }) + "</div></div>";
  }
  function capStats(k) {
    return '<ul class="caps">' + CAPS.map((c) => '<li class="' + (k.can[c[0]] ? "has" : "lacks") + '">' + icon(k.can[c[0]] ? "check" : "close") + esc(c[1]) + "</li>").join("") + "</ul>";
  }
  function infraProvider() {
    const cards = POOL.map((p) => {
      const k = PROVIDER_KINDS[p.kind];
      const sel = S.draft.provider === p.id;
      return '<button type="button" class="pcard' + (sel ? " selected" : "") + (p.state === "problem" ? " problem" : "") + '" data-set="draft.provider=' + p.id + '"' + (sel ? ' aria-pressed="true"' : "") + '><span class="pcard-head"><span class="pcard-glyph">' + icon(k.glyph) + '</span><span class="pcard-name">' + esc(p.name) + '</span><span class="pcard-from">from <b>' + esc(k.from) + "</b>/mo</span></span>" +
        '<span class="pcard-line">' + dot(p.state) + esc(p.state === "problem" ? "Key rejected · 3 h" : p.region) + "</span>" + capStats(k) + '<span class="pcard-foot"><span>' + esc(p.hosts.length ? p.hosts.length + (p.hosts.length === 1 ? " host" : " hosts") : "No host yet") + '</span><span class="mono">' + esc(k.tofu) + "</span></span></button>";
    }).join("");
    const add = '<button type="button" class="pcard pcard-add" data-set="page=settings&pool=adding"><span class="pcard-glyph">' + icon("plus") + '</span><span class="pcard-name">Add a provider</span><span class="pcard-line">Magalu, Locaweb, Lightsail, Vultr, Hetzner or a plain server</span></button>';
    return stepper("provider") + '<h3 class="zone-title">Your pool</h3><div class="pgrid">' + cards + add + "</div>" + foot(null, btn("Choose Host", { variant: "primary", set: "infra=host", disabled: POOL.find((p) => p.id === S.draft.provider).state === "problem" }));
  }
  function infraHost() {
    const p = POOL.find((x) => x.id === S.draft.provider);
    const hosts = p.hosts.map((h) => {
      const H = HOSTS[h];
      const sel = !S.draft.newHost && S.draft.host === h;
      return '<button type="button" class="pcard hcard' + (sel ? " selected" : "") + '" data-set="draft.host=' + h + '&draft.newHost=0"' + (sel ? ' aria-pressed="true"' : "") + '><span class="pcard-head"><span class="pcard-glyph">' + icon("server") + '</span><span class="pcard-name">' + esc(h) + '</span><span class="pcard-from"><b>' + esc(H.price) + "</b></span></span>" +
        '<span class="pcard-line">' + dot("done", true) + esc(H.size) + "</span>" + '<span class="hmeters">' + meter("Memory", H.mem) + meter("Disk", H.disk) + "</span>" + '<span class="pcard-foot"><span>' + esc(H.projects.length + (H.projects.length === 1 ? " project: " : " projects: ") + H.projects.join(", ")) + "</span><span>up " + esc(H.up) + "</span></span></button>";
    }).join("");
    const sizes = '<span class="sizes" role="radiogroup">' + SIZES.map((s) => '<button type="button" role="radio" class="size' + (S.draft.size === s.id ? " on" : "") + '" aria-checked="' + (S.draft.size === s.id) + '" data-set="draft.size=' + s.id + '&draft.newHost=1"><b>' + esc(s.name) + "</b><span>" + esc(s.spec) + "</span><span>" + esc(s.price) + "</span><small>" + esc(s.fits) + "</small></button>").join("") + "</span>";
    const fresh = '<div class="pcard hcard ncard' + (S.draft.newHost ? " selected" : "") + '" data-set="draft.newHost=1" role="button" tabindex="0"><span class="pcard-head"><span class="pcard-glyph">' + icon("plus") + '</span><span class="pcard-name">New host on ' + esc(p.name) + '</span><span class="pcard-from">' + pop(PROVIDER_KINDS[p.kind].regions[0]) + "</span></span>" + sizes + '<span class="pcard-line quiet">' + icon("code") + "Docker, Caddy and Postgres installed on first boot by cloud-init</span></div>";
    return stepper("host") + '<h3 class="zone-title">Hosts on ' + esc(p.name) + '</h3><div class="hgrid">' + hosts + fresh + "</div>" + foot("provider", btn("Describe the Shape", { variant: "primary", set: "infra=shape" }));
  }
  const meter = (label, pct) => '<span class="hm"><span>' + esc(label) + '</span><i><b style="width:' + pct + '%" class="' + (pct > 80 ? "hot" : "") + '"></b></i><span>' + pct + " %</span></span>";

  function infraShape() {
    const p = POOL.find((x) => x.id === S.draft.provider);
    const k = PROVIDER_KINDS[p.kind];
    const d = S.draft;
    const tiles = SERVICES.map((s) => {
      const on = !!d.services[s.id];
      return '<div class="tile' + (on ? " on" : "") + (s.later ? " later" : "") + '">' + '<div class="tile-top" role="button" tabindex="0" data-set="draft.services.' + s.id + "=" + (on ? 0 : 1) + '"' + (s.later ? ' aria-disabled="true"' : "") + ' aria-pressed="' + on + '"><span class="tile-glyph">' + icon(s.glyph) + '</span><span class="tile-name">' + esc(s.name) + '</span><span class="tile-what">' + esc(s.what) + "</span>" + sw(on, null, { disabled: s.later }) + "</div>" +
        (on && s.opts.length ? '<div class="tile-opts">' + s.opts.map((o) => '<label><span>' + esc(o[0]) + "</span>" + (o[0] === "Backups" ? pop(o[1]) : field(o[1], { mono: true, width: 120 })) + "</label>").join("") + "</div>" : "") + "</div>";
    }).join("");
    const hostName = d.newHost ? "a new " + SIZES.find((s) => s.id === d.size).name.toLowerCase() + " host" : d.host;
    const shared = d.newHost ? "" : HOSTS[d.host].projects.length + " other projects";
    const cost = d.newHost ? SIZES.find((s) => s.id === d.size).price : "≈ R$ 0 more · shares " + d.host + " with " + shared;
    const dns = k.can.dns ? '<span class="chip chip-status role-done">' + icon("check") + "DNS on " + esc(p.name) + "</span>" : '<span class="chip chip-status role-working">' + icon("globe") + esc(p.name) + " has no DNS · via Cloudflare</span>";
    return stepper("shape") +
      '<h3 class="zone-title">Services</h3><div class="tiles">' + tiles + "</div>" +
      group("Domain", [row("Domain", field(d.domain, { width: 280 }) + " " + dns), row("Staging", sw(d.staging, "draft.staging=" + (d.staging ? 0 : 1)) + (d.staging ? " " + mono("staging." + d.domain) : "")), row("Production", sw(d.production, "draft.production=" + (d.production ? 0 : 1)) + (d.production ? " " + mono(d.domain) : ""), { help: "A production deploy waits for your pick in the Inbox" })]) +
      group("Rollout", [row("Zero-downtime releases", sw(d.blueGreen, "draft.blueGreen=" + (d.blueGreen ? 0 : 1)), { help: "Two API copies; Caddy switches when the new one is healthy" }), row("Nightly backups", sw(d.backups, "draft.backups=" + (d.backups ? 0 : 1)), { help: "Postgres dump to " + (k.can.objectStorage ? p.name + " object storage" : "Backblaze B2") }), row("Migrations", text("Run before the switch, from the repo’s migrate script"))]) +
      '<div class="cost">' + icon("server") + "<span>On <b>" + esc(hostName) + "</b></span><span class=\"grow\"></span><span class=\"cost-n\">" + esc(cost) + "</span></div>" +
      foot("host", btn("Provision Staging", { variant: "primary", set: "infra=provisioning", glyph: "play" }));
  }

  const PROV_STEPS = ["DNS record staging.billing.tonypine.dev", "Compose stack on br-se1-a", "Caddy route and certificate", "Postgres database and role", "Image billing-api:7c1e9a0 pulled", "Migrations", "Health probe"];
  function infraProvisioning() {
    const n = S.provisioned;
    const list = PROV_STEPS.map((s, i) => '<li class="pstep ' + (i < n ? "passed" : i === n ? "current" : "pending") + '">' + (i < n ? icon("done") : i === n ? dot("working", true) : '<span class="pdot"></span>') + "<span>" + esc(s) + "</span><span class=\"grow\"></span><span class=\"pt\">" + (i < n ? [3, 8, 11, 2, 19, 6, 1][i] + " s" : i === n ? "now" : "") + "</span></li>").join("");
    return situation("working", "Provisioning", "staging on br-se1-a", { lg: true, age: "0:" + String(n * 7 + 4).padStart(2, "0") }) + '<section class="panel"><ol class="psteps">' + list + "</ol></section>" + '<div class="rp-foot">' + btn("Stop", { variant: "quiet", set: "infra=shape" }) + "</div>";
  }

  function envTable(r, failed) {
    const rows = r.envs.map((e) => {
      const prod = e === "production";
      const bad = failed && prod;
      return '<tr><td>' + dot(bad ? "problem" : "done", !bad) + " " + esc(e) + "</td><td>" + mono(prod ? r.domain : "staging." + r.domain) + "</td><td class=\"mono\">" + esc(bad ? "v117 · a9f2c40" : r.version.split(" (")[0]) + "</td><td>" + esc(bad ? "Rolled back 24 min ago" : "Healthy · " + r.deployed) + "</td><td class=\"acts\">" + btn("Open", { size: "sm", variant: "quiet", glyph: "external" }) + btn("Logs", { size: "sm", variant: "quiet" }) + (prod ? btn(bad ? "Retry" : "Deploy", { size: "sm", variant: bad ? "primary" : "" }) : "") + "</td></tr>";
    }).join("");
    return '<table class="table rp-table"><thead><tr><th>Environment</th><th>Domain</th><th>Version</th><th>State</th><th></th></tr></thead><tbody>' + rows + "</tbody></table>";
  }
  function infraLive(r, failed) {
    const H = HOSTS[r.host];
    const P = POOL.find((p) => p.id === r.provider);
    const sit = failed ? situation("problem", "Needs attention", "production failed its health probe · v117 is back", { lg: true }) : situation("done", "Healthy", r.envs.length === 2 ? "staging and production" : "production", { lg: true, age: "deployed " + r.deployed });
    const svc = '<span class="svcs">' + [["bolt", "API", "done"], ["db", "Postgres", "done"], ["globe", "Static", "done"]].map((s) => '<span class="svc">' + icon(s[0]) + esc(s[1]) + dot(failed && s[1] === "API" ? "problem" : "done") + "</span>").join("") + "</span>";
    return '<div class="rp-live-head">' + sit + '<span class="grow"></span>' + btn("Change Shape…", { size: "sm" }) + btn("Snapshot", { size: "sm", glyph: "camera" }) + "</div>" +
      (failed ? group("", [line('<div class="fail">' + icon("problem") + "<div><b>GET https://hub.tonypine.dev/healthz → 502</b> for 60 s after the switch. Caddy was moved back to v117 at 14:21. The run that shipped v118 is TP-1702; its logs are on the ticket.</div>" + btn("Open TP-1702", { size: "sm", glyph: "external" }) + "</div>")]) : "") +
      '<h3 class="zone-title">Environments</h3><section class="panel pad0">' + envTable(r, failed) + "</section>" +
      group("Where it runs", [row("Provider", dot(P.state) + " " + text(P.name) + " " + text(P.region, "quiet")), row("Host", mono(r.host) + " " + text(H.size, "quiet") + " " + text("· shared with " + H.projects.filter((p) => p !== r.key).join(", "), "quiet")), row("Services", svc), row("Rollout", text("Zero-downtime, nightly backups, migrations before the switch")), row("Last backup", text("today 03:00 · 412 MB · 30 kept"))]) +
      group("Cost", [row("This project", text("≈ R$ 34/mo · a third of " + r.host)), row("Host", text(H.price + " · " + H.projects.length + " projects"))]);
  }

  function infraSection(r) {
    const inf = infraOf(r);
    if (inf === "none") return infraNone();
    if (inf === "provider") return infraProvider();
    if (inf === "host") return infraHost();
    if (inf === "shape") return infraShape();
    if (inf === "provisioning") return infraProvisioning();
    return infraLive(r, inf === "failed");
  }

  function reposPage() {
    const r = repo();
    const body = S.section === "source" ? sourceSection(r) : S.section === "linear" ? linearSection(r) : S.section === "workflow" ? workflowSection(r) : S.section === "review" ? reviewSection(r) : infraSection(r);
    const title = '<div class="rp-title"><h2>' + esc(r.name) + "</h2>" + situation(r.state === "problem" ? "problem" : r.state, r.state === "done" ? "Flowing" : r.state === "idle" ? "Paused by you" : r.state === "problem" ? "Needs attention" : "Waiting on you", r.state === "done" ? r.running + " working, " + r.queue + " queued" : r.state === "idle" ? "since Saturday" : r.state === "problem" ? "a deploy failed" : "no infrastructure yet") + '<span class="grow"></span>' + btn(r.state === "idle" ? "Resume" : "Pause", { size: "sm", glyph: r.state === "idle" ? "play" : "pause" }) + iconBtn("more", "More") + "</div>";
    return '<div class="rp">' + repoList() + '<div class="rp-main">' + title + '<div class="rp-split">' + sectionMenu() + '<div class="rp-content" data-section="' + S.section + '">' + body + "</div></div></div></div>";
  }

  /* ---------- Settings › Infrastructure ---------- */
  function settingsMenu() {
    return '<nav class="rp-sections st-sections" aria-label="Settings sections">' + SETTINGS_SECTIONS.map((s) => '<button type="button" class="nav-row"' + (S.settingsSection === s[0] ? ' aria-current="page"' : "") + ' data-set="settingsSection=' + s[0] + '">' + icon(s[2]) + '<span class="label">' + esc(s[1]) + "</span>" + (s[0] === "infrastructure" && S.pool === "pool" ? '<span class="count role-problem">1</span>' : "") + "</button>").join("") + "</nav>";
  }
  function poolCard(p) {
    return '<button type="button" class="ini-item list-card"' + (S.poolSel === p.id ? ' aria-selected="true"' : "") + ' data-set="poolSel=' + p.id + '"><span class="top"><span class="ident">' + esc(p.name) + '</span><span class="n">' + esc(p.fact) + '</span></span><span class="legend"><span>' + dot(p.state, p.state === "done") + esc(p.status) + "</span></span></button>";
  }
  function poolDetail(p) {
    const k = PROVIDER_KINDS[p.kind];
    const hosts = p.hosts.length ? p.hosts.map((h) => line('<span class="act">' + icon("server") + "<b>" + esc(h) + "</b><span>" + esc(HOSTS[h].size) + "</span><span class=\"quiet\">" + esc(HOSTS[h].projects.join(", ")) + '</span><span class="grow"></span>' + text(HOSTS[h].price, "quiet") + "</span>")) : [line(text("No host yet", "quiet"))];
    return '<div class="st-detail"><div class="rp-title"><h2>' + esc(p.name) + "</h2>" + situation(p.state, p.state === "done" ? "Available" : p.state === "problem" ? "Key rejected" : "Not in use", p.state === "problem" ? "since 06:40" : p.state === "done" ? "checked " + p.checked : "", { waits: p.error || "" }) + '<span class="grow"></span>' + btn("Remove…", { size: "sm", variant: "destructive" }) + "</div>" +
      group("Access", [row("Key", mono(p.key) + " " + btn("Replace…", { size: "sm" }) + " " + btn("Test Connection", { size: "sm", variant: "quiet" }), { error: p.state === "problem" ? "401 Unauthorized at 06:40 today" : "" }), row("Region", pop(p.region)), row("Terraform provider", mono(k.tofu) + " " + text(k.hint, "quiet"))]) +
      group("Can do", [line('<div class="caps caps-lg">' + CAPS.map((c) => '<span class="' + (k.can[c[0]] ? "has" : "lacks") + '">' + icon(k.can[c[0]] ? "check" : "close") + esc(c[1]) + (c[0] === "dns" && !k.can.dns ? " · via Cloudflare" : "") + "</span>").join("") + "</div>")]) +
      group("Hosts", hosts, { action: btn("New Host…", { size: "sm", glyph: "plus" }) }) + "</div>";
  }
  function poolEmpty() {
    return '<div class="rp-empty"><div class="empty"><span class="glyph-wrap">' + icon("cloud") + '</span><h3>No providers</h3><p>A provider is a cloud account Symphony can create hosts on. Repos pick from this pool.</p>' + btn("Add Provider…", { variant: "primary", glyph: "plus", set: "pool=adding" }) + "</div></div>";
  }
  function addSheet(checking) {
    const kinds = Object.keys(PROVIDER_KINDS).map((id) => { const k = PROVIDER_KINDS[id]; return '<button type="button" class="kcard' + (S.addKind === id ? " on" : "") + '" data-set="addKind=' + id + '" aria-pressed="' + (S.addKind === id) + '">' + icon(k.glyph) + "<b>" + esc(k.name) + "</b><span>" + esc(k.hint) + "</span></button>"; }).join("");
    const k = PROVIDER_KINDS[S.addKind];
    const checks = [["Credentials", "accepted", "done"], ["Regions", k.regions.length + " · " + k.regions[0], "done"], ["Sizes", "14, from " + k.from + "/mo", "done"], ["Quota", "10 instances, 0 used", "done"], ["DNS", k.can.dns ? "offered" : "not offered · Cloudflare will hold the records", k.can.dns ? "done" : "working"], ["cloud-init", k.can.cloudInit ? "supported" : "not supported · setup over SSH", k.can.cloudInit ? "done" : "working"]];
    const body = checking ? '<ol class="psteps">' + checks.map((c, i) => '<li class="pstep ' + (i < 4 ? "passed" : i === 4 ? "current" : "pending") + '">' + (i < 4 ? icon(c[2]) : i === 4 ? dot("working", true) : '<span class="pdot"></span>') + "<span><b>" + esc(c[0]) + "</b> · " + esc(c[1]) + "</span></li>").join("") + "</ol>" :
      '<div class="kgrid">' + kinds + "</div>" + group("", [row("Name", field(k.name + (S.addKind === "ssh" ? "" : " · main"), { width: 280 })), row(S.addKind === "ssh" ? "Host" : "API key", S.addKind === "ssh" ? field("root@203.0.113.7", { mono: true, width: 280 }) : field("", { type: "password", placeholder: "Pasted here, kept in the Keychain", width: 280 }), { help: S.addKind === "ssh" ? "Symphony adds its own SSH key" : "Symphony only reads it to create hosts" }), row("Region", pop(k.regions[0]))]);
    return '<div class="sheet-scrim rp-scrim"><div class="sheet"><div class="sheet-head"><h2>' + (checking ? "Checking " + esc(k.name) : "Add a provider") + "</h2>" + (checking ? "" : '<p class="sub">An account Symphony can create hosts on.</p>') + iconBtn("close", "Close", { set: "pool=empty" }) + '</div><div class="sheet-body">' + body + '</div><div class="sheet-foot">' + btn("Cancel", { variant: "quiet", set: "pool=empty" }) + (checking ? btn("Add to the Pool", { variant: "primary", set: "pool=pool", disabled: true }) : btn("Check and Add", { variant: "primary", set: "pool=checking" })) + "</div></div></div>";
  }
  function settingsPage() {
    const content = S.pool === "pool" ? '<div class="st-pool"><aside class="rp-list"><h3 class="zone-title">In use</h3><div class="ini-list">' + POOL.filter((p) => p.hosts.length).map(poolCard).join("") + '</div><h3 class="zone-title">Not in use</h3><div class="ini-list">' + POOL.filter((p) => !p.hosts.length).map(poolCard).join("") + '</div><div class="rp-add">' + btn("Add Provider…", { glyph: "plus", size: "sm", set: "pool=adding" }) + "</div></aside>" + poolDetail(POOL.find((p) => p.id === S.poolSel)) + "</div>" : poolEmpty();
    return '<div class="rp st"><div class="rp-split st-split">' + settingsMenu() + '<div class="rp-content st-content">' + content + "</div></div>" + (S.pool === "adding" || S.pool === "checking" ? addSheet(S.pool === "checking") : "") + "</div>";
  }

  /* ---------- Render and wiring ---------- */
  function render() {
    const crumbs = S.page === "repos" ? '<a class="win-crumb" href="#" onclick="return false">Factory</a>' + icon("right") + '<span class="here">Repos</span>' : '<a class="win-crumb" href="#" onclick="return false">Factory</a>' + icon("right") + '<a class="win-crumb" href="#" onclick="return false">Settings</a>' + icon("right") + '<span class="here">Infrastructure</span>';
    $("#win").innerHTML = sidebar() + '<div class="win-main">' + toolbar(crumbs) + '<div class="win-body"><div class="section-frame">' + (S.page === "repos" ? reposPage() : settingsPage()) + "</div></div>" + status() + "</div>";
    syncBench();
  }
  function set(path, value) {
    const parts = path.split(".");
    let o = S;
    while (parts.length > 1) o = o[parts.shift()];
    const key = parts[0];
    o[key] = value === "0" ? false : value === "1" ? true : value;
  }
  let timer = null;
  function apply(spec) {
    spec.split("&").forEach((kv) => { const i = kv.indexOf("="); set(kv.slice(0, i), kv.slice(i + 1)); });
    if (S.infra === "provisioning") { S.provisioned = 0; clearTimeout(timer); tick(); } else clearTimeout(timer);
    if (S.pool === "checking") { clearTimeout(timer); timer = setTimeout(() => { S.pool = "pool"; S.poolSel = "magalu-main"; render(); }, 3200); }
    render();
  }
  function tick() {
    timer = setTimeout(() => { S.provisioned++; if (S.provisioned >= PROV_STEPS.length) { S.infra = "healthy"; const r = repo(); r.host = S.draft.newHost ? "br-se1-c" : S.draft.host; r.provider = S.draft.provider; r.domain = S.draft.domain; r.envs = ["staging"]; r.version = "v1 · 7c1e9a0"; r.deployed = "just now"; r.state = "done"; r.status = "Flowing"; if (S.draft.newHost) HOSTS["br-se1-c"] = { provider: S.draft.provider, size: SIZES.find((s) => s.id === S.draft.size).spec, region: "br-se1", projects: [r.key], mem: 12, disk: 9, price: SIZES.find((s) => s.id === S.draft.size).price, up: "1 min" }; else HOSTS[r.host].projects.push(r.key); render(); return; } render(); tick(); }, 900);
  }
  document.addEventListener("click", (e) => {
    const t = e.target.closest("[data-set]");
    if (!t || t.getAttribute("aria-disabled") === "true") return;
    e.preventDefault();
    apply(t.getAttribute("data-set"));
  });

  /* The bench above the window: jump to any state */
  const bench = { page: $("#bPage"), repo: $("#bRepo"), section: $("#bSection"), infra: $("#bInfra"), pool: $("#bPool") };
  bench.repo.innerHTML = REPOS.map((r) => '<option value="' + r.key + '">' + esc(r.name) + "</option>").join("");
  bench.section.innerHTML = SECTIONS.map((s) => '<option value="' + s[0] + '">' + esc(s[1]) + "</option>").join("");
  bench.infra.innerHTML = '<option value="">As the repo is</option>' + INFRA_STATES.map((s) => '<option value="' + s[0] + '">' + esc(s[1]) + "</option>").join("");
  Object.keys(bench).forEach((k) => bench[k].addEventListener("change", () => { if (k === "repo") S.infra = ""; apply(k + "=" + bench[k].value); }));
  function syncBench() {
    bench.page.value = S.page; bench.repo.value = S.repo; bench.section.value = S.section; bench.infra.value = S.infra; bench.pool.value = S.pool;
    document.querySelectorAll(".bench [data-for]").forEach((l) => { l.hidden = l.getAttribute("data-for") !== S.page; });
    $("#bNote").textContent = S.page === "repos" ? "Click through: Set Up Infrastructure → provider → host → shape → Provision." : "Add Provider… opens the sheet; Check and Add runs the check and lands in the pool.";
  }
  render();
})();
