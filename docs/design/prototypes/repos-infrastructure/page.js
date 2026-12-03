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
  /* ---------- Fixtures: the rows of the design page (section 3.2) ---------- */
  const PRICES_AS_OF = "list price on 2026-12-03";
  const PROVIDERS = {
    magalu: { id: "prv_magalu", name: "Magalu Cloud", driver: "magalu", glyph: "cloud", credentialFields: [["api_key", "API key"]], regions: ["br-se1 · São Paulo", "br-ne1 · Fortaleza"],
      sizes: [{ id: "cloud-bs1.small", name: "Small", spec: "2 vCPU · 4 GB · 50 GB", price: "R$ 103/mo" }, { id: "cloud-bs1.medium", name: "Medium", spec: "4 vCPU · 8 GB · 100 GB", price: "R$ 220/mo" }, { id: "cloud-bs1.large", name: "Large", spec: "8 vCPU · 16 GB · 200 GB", price: "R$ 440/mo" }] },
    locaweb: { id: "prv_locaweb", name: "Locaweb Cloud", driver: "cloudstack", glyph: "cloud", credentialFields: [["api_key", "API key"], ["secret_key", "Secret key"]], regions: ["sao-paulo · São Paulo"],
      sizes: [{ id: "cloud-2-4", name: "Small", spec: "2 vCPU · 4 GB · 40 GB", price: "R$ 115/mo" }, { id: "cloud-4-8", name: "Medium", spec: "4 vCPU · 8 GB · 80 GB", price: "R$ 235/mo" }] },
    owned: { id: "prv_owned", name: "Owned", driver: "none", glyph: "server", credentialFields: [], regions: [], sizes: [] },
  };
  const DOMAIN_PROVIDERS = { cloudflare: { id: "dpv_cloudflare", name: "Cloudflare", driver: "cloudflare", glyph: "globe", credentialFields: [["api_token", "API token"]] } };

  const PROVIDER_ACCOUNTS = [
    { id: "magalu-main", provider: "magalu", name: "Magalu · main", region: "br-se1 · São Paulo", check: "ok", checkedAt: "today 09:12", secret: "mgc_••••••••3f9a" },
    { id: "locaweb-tonypine", provider: "locaweb", name: "Locaweb · tonypine", region: "sao-paulo · São Paulo", check: "refused", checkedAt: "3 h ago", reason: "The API key was refused (401).", secret: "lw_••••••••b2e1" },
    { id: "owned", provider: "owned", name: "Owned", region: "", check: null, checkedAt: "" },
  ];
  const DOMAIN_ACCOUNTS = [
    { id: "cloudflare-tonypine", provider: "cloudflare", name: "Cloudflare · tonypine", check: "ok", checkedAt: "today 09:12", secret: "cf_••••••••9c04", zones: ["mayor.com.br", "cycle.app", "tonypine.dev"] },
  ];
  const HOSTS = {
    "br-se1-a": { account: "magalu-main", createdBy: "symphony", region: "br-se1", size: "cloud-bs1.small", spec: "2 vCPU · 4 GB · 50 GB", price: "R$ 103/mo", ingress: "public_ip", ip: "201.23.4.5", agent: "0.1.4", heartbeat: "4 s ago", mem: 37, disk: 18, up: "41 days" },
    "sp-a": { account: "locaweb-tonypine", createdBy: "symphony", region: "sao-paulo", size: "cloud-2-4", spec: "2 vCPU · 4 GB · 40 GB", price: "R$ 115/mo", ingress: "tunnel", agent: "0.1.4", heartbeat: "6 s ago", mem: 61, disk: 44, up: "12 days" },
    "windows-vm": { account: "owned", createdBy: "person", region: "", size: "", spec: "4 vCPU · 8 GB · 80 GB (reported)", price: "", ingress: "tunnel", agent: "0.1.4", heartbeat: "2 s ago", enrolled: "today 01:40", mem: 8, disk: 5, up: "4 h" },
  };
  const SERVICES = [
    { id: "site", name: "Site", glyph: "globe", what: "Next.js, ISR, one process per core", opts: [["Size", "s"], ["Edge cache", "60 s"]] },
    { id: "api", name: "API", glyph: "bolt", what: "Node, one process per core, a DB pool", opts: [["Size", "s"], ["Public cache", "on"]] },
    { id: "worker", name: "Worker", glyph: "layers", what: "Background jobs, no public port", opts: [["Size", "s"]] },
    { id: "postgres", name: "Postgres", glyph: "db", what: "One instance, a database per environment", opts: [["Disk", "20 GB"], ["Dump", "nightly, 7 kept"]] },
    { id: "redis", name: "Redis", glyph: "box", what: "Present when the app declares it", opts: [] },
  ];
  const SIZES = [["s", "Small"], ["m", "Medium"], ["l", "Large"]];
  // environments: name → host, revision, status. "projects on a host" is a query over these, never a field of a host.
  const REPOS = [
    { key: "mayor-profile", name: "mayor-profile", github: "tonypine/mayor-profile", path: "~/repos/mayor-profile", branch: "main", team: "Tonypine", project: "Mayor Profile", labels: "symphony", running: 2, queue: 4, state: "done", status: "Flowing · 2 working", infra: "live", domainAccount: "cloudflare-tonypine",
      environments: [{ name: "production", host: "br-se1-a", domain: "mayor.com.br", revision: 3, savedBy: "tony", savedAt: "today 14:02", applied: 3, status: "live", tree: "8c1f2a0", deployed: "today 14:02" }, { name: "staging", host: "windows-vm", domain: "staging.mayor.com.br", revision: 2, savedBy: "tony", savedAt: "today 01:52", applied: 2, status: "live", tree: "8c1f2a0", deployed: "today 14:03" }],
      services: { site: true, api: true, worker: true, postgres: true, redis: true } },
    { key: "billing-api", name: "billing-api", github: "tonypine/billing-api", path: "~/repos/billing-api", branch: "main", team: "Tonypine", project: "Billing", labels: "symphony", running: 0, queue: 2, state: "you", status: "No infrastructure", infra: "none", environments: [], services: {} },
    { key: "symphony-hub", name: "symphony-hub", github: "tonypine/symphony-hub", path: "~/repos/symphony-hub", branch: "main", team: "Tonypine", project: "Job Search Hub", labels: "symphony, hub", running: 1, queue: 7, state: "problem", status: "Deploy failed · 24 min", infra: "failed", domainAccount: "cloudflare-tonypine",
      environments: [{ name: "production", host: "sp-a", domain: "hub.tonypine.dev", revision: 7, savedBy: "tony", savedAt: "Nov 28", applied: 7, status: "failed", tree: "2bb04d1", deployed: "24 min ago", cause: "api failed its health check for 60 s; the host kept a9f2c40" }],
      services: { site: false, api: true, worker: true, postgres: true, redis: false } },
    { key: "docs-site", name: "docs-site", github: "tonypine/docs-site", path: "~/repos/docs-site", branch: "main", team: "Tonypine", project: "Docs", labels: "symphony", running: 0, queue: 0, state: "idle", status: "Paused by you · 3 days", infra: "live", domainAccount: "cloudflare-tonypine",
      environments: [{ name: "production", host: "br-se1-a", domain: "docs.tonypine.dev", revision: 1, savedBy: "tony", savedAt: "Nov 20", applied: 1, status: "live", tree: "e01c77d", deployed: "5 days ago" }],
      services: { site: true, api: false, worker: false, postgres: false, redis: false } },
  ];
  const SECTIONS = [["source", "Source", "repo"], ["linear", "Linear", "journal"], ["workflow", "Workflow", "doc"], ["review", "Review", "shield"], ["infra", "Infrastructure", "cloud"]];
  const INFRA_STATES = [["none", "No environment"], ["provider", "Choosing a provider"], ["host", "Choosing a host"], ["environment", "Describing the environment"], ["plan", "The plan, on Save"], ["provisioning", "Applying"], ["live", "Live"], ["failed", "Deploy failed"]];
  const SETTINGS_SECTIONS = [["symphony", "Symphony", "gear"], ["notifications", "Notifications", "bell"], ["updates", "Updates", "arrow"], ["agents", "Agents", "pulse"], ["tickets", "Tickets", "doc"], ["connections", "GitHub and Linear", "link"], ["review", "Review and QA", "shield"], ["infrastructure", "Infrastructure", "cloud"], ["records", "Records", "tray"], ["environment", "Environment", "key"]];

  /* ---------- State ---------- */
  const S = { page: "repos", repo: "billing-api", section: "infra", infra: "", draft: { account: "magalu-main", host: "br-se1-a", newHost: false, size: "cloud-bs1.small", name: "production", services: { site: true, api: true, worker: false, postgres: true, redis: false }, domain: "billing.tonypine.dev", proxied: true, health: "/healthz", drain: "15" }, provisioned: 0, pool: "pool", poolSel: "magalu-main", addKind: "magalu", settingsSection: "infrastructure" };
  const repo = () => REPOS.find((r) => r.key === S.repo);
  const infraOf = (r) => (S.infra && r.key === S.repo ? S.infra : r.infra);
  const accountOf = (id) => PROVIDER_ACCOUNTS.find((a) => a.id === id);
  const providerOf = (a) => PROVIDERS[a.provider];
  const hostsOf = (accountId) => Object.keys(HOSTS).filter((h) => HOSTS[h].account === accountId);
  const projectsOn = (host) => REPOS.filter((r) => r.environments.some((e) => e.host === host)).map((r) => r.key);
  const checkWord = (a) => a.check === "ok" ? "Checked" : a.check === "refused" ? "Refused" : "";
  const checkRole = (a) => a.check === "ok" ? "done" : a.check === "refused" ? "problem" : "idle";

  /* ---------- Window chrome ---------- */
  const DEST = [{ id: "home", label: "Home", glyph: "home", count: 2, role: "you" }, { id: "journal", label: "Journal", glyph: "journal" }, { id: "work", label: "Work", glyph: "grid" }, { id: "insights", label: "Insights", glyph: "chart" },
    { id: "factory", label: "Factory", glyph: "factory", count: 1, role: "problem", children: [["setup", "Setup", "wrench"], ["repos", "Repos", "repo"], ["runs", "Runs", "run-start"], ["providers", "Providers", "cloud"], ["diagnostics", "Diagnostics", "pulse"], ["settings", "Settings", "gear"]] }];
  function navRow(id, label, glyph, child, count, role) {
    const here = S.page === id;
    return '<button type="button" class="nav-row' + (child ? " child" : "") + '"' + (here ? ' aria-current="page"' : "") + (id === "repos" || id === "settings" ? ' data-set="page=' + id + '"' : "") + ">" + icon(glyph) + '<span class="label">' + esc(label) + "</span>" + (count ? '<span class="count role-' + role + '">' + count + "</span>" : "") + "</button>";
  }
  const sidebar = () => '<aside class="win-side" aria-label="Destinations"><div class="win-lights" aria-hidden="true"><i></i><i></i><i></i></div><nav class="win-nav">' + DEST.map((d) => navRow(d.id, d.label, d.glyph, false, d.count, d.role) + (d.children ? d.children.map((c) => navRow(c[0], c[1], c[2], true)).join("") : "")).join("") + "</nav></aside>";
  const toolbar = (crumbs) => '<header class="win-bar" role="toolbar" aria-label="Window">' + iconBtn("sidebar", "Hide the sidebar") + '<span class="nav-pair">' + iconBtn("left", "Back") + iconBtn("right", "Forward", { disabled: true }) + '</span><span class="sep"></span><nav class="win-crumbs" aria-label="Where you are">' + crumbs + '</nav><span class="grow"></span><div class="field sz-sm win-search"><div class="input search">' + icon("search") + '<input type="search" aria-label="Find a ticket" placeholder="Find a ticket"></div></div><span class="with-count">' + iconBtn("tray", "Inbox") + '<span class="count role-you">2</span></span>' + iconBtn("refresh", "Refresh") + "</header>";
  const status = () => '<footer class="win-status"><button type="button" class="dispatch">' + dot("done", true) + "<span>Dispatch on</span></button><span class=\"sep\"></span><span>3 in progress</span><span>13 in the queue</span><span>2 need you</span><span class=\"grow\"></span><span class=\"build\">Symphony 0.0.1.1210</span><span class=\"dot-label\">" + dot("done") + "<span>Connected</span></span></footer>";

  /* ---------- Repos page ---------- */
  function repoCard(r) {
    const inf = infraOf(r);
    const role = inf === "none" ? "you" : inf === "failed" ? "problem" : r.state;
    const st = inf === "none" ? "No environment" : inf === "failed" ? "Deploy failed · 24 min" : inf === "provisioning" ? "Applying…" : ["provider", "host", "environment", "plan"].indexOf(inf) >= 0 ? "Describing an environment" : r.status;
    return '<button type="button" class="ini-item list-card"' + (r.key === S.repo ? ' aria-selected="true"' : "") + ' data-set="repo=' + r.key + '"><span class="top"><span class="ident">' + esc(r.name) + '</span><span class="n">' + (r.running ? r.running + " working" : r.queue ? r.queue + " queued" : "") + '</span></span><span class="legend"><span>' + dot(role, role === "done" && r.running > 0 || inf === "provisioning") + esc(st) + "</span></span></button>";
  }
  function repoList() {
    return '<aside class="rp-list"><div class="ini-list">' + REPOS.map(repoCard).join("") + '</div><div class="rp-add">' + btn("Add Repo…", { glyph: "plus", size: "sm" }) + "</div></aside>";
  }
  function sectionMenu() {
    const inf = infraOf(repo());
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

  /* ---------- Infrastructure section: a repository's environments ---------- */
  const STEPS = [["provider", "Provider"], ["host", "Host"], ["environment", "Environment"]];
  function stepper(at) {
    const i = STEPS.findIndex((s) => s[0] === at);
    return '<ol class="steps rp-steps">' + STEPS.map((s, n) => '<li class="step ' + (n < i ? "passed role-done" : n === i ? "current role-working" : "pending") + '"><span class="name">' + (n < i ? icon("check") : "") + esc(s[1]) + '</span><span class="bar"></span><span class="state">' + (n < i ? "Chosen" : n === i ? "Now" : "Next") + "</span></li>").join("") + "</ol>";
  }
  const foot = (back, next) => '<div class="rp-foot">' + (back ? btn("Back", { set: "infra=" + back, variant: "quiet" }) : btn("Cancel", { set: "infra=none", variant: "quiet" })) + '<span class="grow"></span>' + next + "</div>";

  function infraNone() {
    return '<div class="rp-empty"><div class="empty"><span class="glyph-wrap">' + icon("cloud") + '</span><h3>No environment</h3><p>Pick a host from your pool and describe the environment; Symphony creates it and deploys every merge to it.</p>' + btn("Add an Environment", { variant: "primary", set: "infra=provider", glyph: "plus" }) + "</div></div>";
  }
  function hostLine(h) {
    const H = HOSTS[h];
    const on = projectsOn(h);
    return dot("done", true) + esc(H.spec) + (on.length ? " · " + esc(on.join(", ")) : " · nothing yet");
  }
  function infraProvider() {
    const cards = PROVIDER_ACCOUNTS.map((a) => {
      const p = providerOf(a);
      const sel = S.draft.account === a.id;
      const hosts = hostsOf(a.id);
      const linev = a.check === "refused" ? dot("problem") + esc("Refused · " + a.checkedAt) : a.provider === "owned" ? dot(hosts.length ? "done" : "idle", hosts.length > 0) + esc(hosts.length ? hosts.length + (hosts.length === 1 ? " machine enrolled" : " machines enrolled") : "No machine enrolled") : dot("done", true) + esc(a.region);
      const from = p.sizes.length ? '<span class="pcard-from">from <b>' + esc(p.sizes[0].price.replace("/mo", "")) + "</b>/mo</span>" : "";
      return '<button type="button" class="pcard' + (sel ? " selected" : "") + (a.check === "refused" ? " problem" : "") + '" data-set="draft.account=' + a.id + '"' + (sel ? ' aria-pressed="true"' : "") + '><span class="pcard-head"><span class="pcard-glyph">' + icon(p.glyph) + '</span><span class="pcard-name">' + esc(a.name) + "</span>" + from + "</span>" +
        '<span class="pcard-line">' + linev + "</span>" + '<span class="pcard-foot"><span>' + esc(hosts.length ? hosts.length + (hosts.length === 1 ? " host" : " hosts") : "No host yet") + '</span><span class="mono">' + esc(p.driver === "none" ? "cloud-init you boot" : "driver " + p.driver) + "</span></span></button>";
    }).join("");
    const add = '<button type="button" class="pcard pcard-add" data-set="page=settings&pool=adding"><span class="pcard-glyph">' + icon("plus") + '</span><span class="pcard-name">Add a provider</span><span class="pcard-line">Settings › Infrastructure</span></button>';
    const chosen = accountOf(S.draft.account);
    return stepper("provider") + '<h3 class="zone-title">Hosts</h3><div class="pgrid">' + cards + add + "</div>" + foot(null, btn("Choose Host", { variant: "primary", set: "infra=host", disabled: chosen.check === "refused" || (chosen.provider === "owned" && !hostsOf("owned").length) }));
  }
  function hostCard(h, sel) {
    const H = HOSTS[h];
    return '<button type="button" class="pcard hcard' + (sel ? " selected" : "") + '" data-set="draft.host=' + h + '&draft.newHost=0"' + (sel ? ' aria-pressed="true"' : "") + '><span class="pcard-head"><span class="pcard-glyph">' + icon("server") + '</span><span class="pcard-name">' + esc(h) + '</span><span class="pcard-from">' + (H.price ? "<b>" + esc(H.price) + "</b>" : esc(H.ingress === "tunnel" ? "tunnel" : "")) + "</span></span>" +
      '<span class="pcard-line">' + hostLine(h) + "</span>" + '<span class="hmeters">' + meter("Memory", H.mem) + meter("Disk", H.disk) + "</span>" + '<span class="pcard-foot"><span>' + esc("agent " + H.agent + " · " + H.heartbeat) + "</span><span>up " + esc(H.up) + "</span></span></button>";
  }
  function infraHost() {
    const a = accountOf(S.draft.account);
    const p = providerOf(a);
    const hosts = hostsOf(a.id).map((h) => hostCard(h, !S.draft.newHost && S.draft.host === h)).join("");
    const sizes = '<span class="sizes" role="radiogroup">' + p.sizes.map((s) => '<button type="button" role="radio" class="size' + (S.draft.size === s.id ? " on" : "") + '" aria-checked="' + (S.draft.size === s.id) + '" data-set="draft.size=' + s.id + '&draft.newHost=1"><b>' + esc(s.name) + "</b><span>" + esc(s.spec) + "</span><span>" + esc(s.price) + "</span><small>" + esc(s.id) + "</small></button>").join("") + "</span>";
    const fresh = p.driver === "none" ? "" : '<div class="pcard hcard ncard' + (S.draft.newHost ? " selected" : "") + '" data-set="draft.newHost=1" role="button" tabindex="0"><span class="pcard-head"><span class="pcard-glyph">' + icon("plus") + '</span><span class="pcard-name">New host on ' + esc(a.name) + '</span><span class="pcard-from">' + pop(a.region) + "</span></span>" + sizes + '<span class="pcard-line quiet">' + icon("code") + esc(PRICES_AS_OF + " · the agent installed by cloud-init on first boot") + "</span></div>";
    const addMachine = p.driver === "none" ? '<button type="button" class="pcard pcard-add" data-set="page=settings&pool=machine&poolSel=owned"><span class="pcard-glyph">' + icon("plus") + '</span><span class="pcard-name">Add a machine</span><span class="pcard-line">Settings › Infrastructure › Owned</span></button>' : "";
    return stepper("host") + '<h3 class="zone-title">Hosts on ' + esc(a.name) + '</h3><div class="hgrid">' + hosts + fresh + addMachine + "</div>" + foot("provider", btn("Describe the Environment", { variant: "primary", set: "infra=environment" }));
  }
  const meter = (label, pct) => '<span class="hm"><span>' + esc(label) + '</span><i><b style="width:' + pct + '%" class="' + (pct > 80 ? "hot" : "") + '"></b></i><span>' + pct + " %</span></span>";

  function tiles(services, editable) {
    return '<div class="tiles">' + SERVICES.map((s) => {
      const on = !!services[s.id];
      return '<div class="tile' + (on ? " on" : "") + '">' + '<div class="tile-top" role="button" tabindex="0"' + (editable ? ' data-set="draft.services.' + s.id + "=" + (on ? 0 : 1) + '"' : ' aria-disabled="true"') + ' aria-pressed="' + on + '"><span class="tile-glyph">' + icon(s.glyph) + '</span><span class="tile-name">' + esc(s.name) + '</span><span class="tile-what">' + esc(s.what) + "</span>" + sw(on) + "</div>" +
        (on && s.opts.length ? '<div class="tile-opts">' + s.opts.map((o) => '<label><span>' + esc(o[0]) + "</span>" + (o[0] === "Size" ? pop(SIZES.find((z) => z[0] === o[1])[1]) : o[0] === "Public cache" || o[0] === "Dump" ? pop(o[1]) : field(o[1], { mono: true, width: 110 })) + "</label>").join("") + "</div>" : "") + "</div>";
    }).join("") + "</div>";
  }
  function costLine(d) {
    const a = accountOf(d.account);
    const p = providerOf(a);
    const hostName = d.newHost ? "a new " + p.sizes.find((s) => s.id === d.size).name.toLowerCase() + " host on " + a.name : d.host;
    const others = d.newHost ? [] : projectsOn(d.host).filter((k) => k !== S.repo);
    const cost = d.newHost ? p.sizes.find((s) => s.id === d.size).price + " · " + PRICES_AS_OF : HOSTS[d.host].price ? "≈ R$ 0 more · shares " + d.host + (others.length ? " with " + others.join(", ") : "") : "your machine";
    return '<div class="cost">' + icon("server") + "<span>On <b>" + esc(hostName) + "</b></span><span class=\"grow\"></span><span class=\"cost-n\">" + esc(cost) + "</span></div>";
  }
  function infraEnvironment() {
    const d = S.draft;
    const da = DOMAIN_ACCOUNTS[0];
    return stepper("environment") +
      group("Environment", [row("Name", pop(d.name, { set: "draft.name=" + (d.name === "production" ? "staging" : "production") }))]) +
      '<h3 class="zone-title">Services</h3>' + tiles(d.services, true) +
      group("Domain", [row("Domain", field(d.domain, { width: 280 })), row("Domain provider", pop(da.name) + " " + dot(checkRole(da)) + " " + text(checkWord(da) + " " + da.checkedAt, "quiet")), row("Proxied", sw(d.proxied, "draft.proxied=" + (d.proxied ? 0 : 1)) + " " + text(d.proxied ? "Cloudflare in front: TLS, cache, DDoS absorbed" : "Direct to the host", "quiet"))]) +
      group("Rollout", [row("Health path", field(d.health, { mono: true, width: 160 })), row("Drain", field(d.drain, { mono: true, width: 80, trail: "s" }) + " " + text("the old container stops this long after the new one is healthy", "quiet"))]) +
      costLine(d) +
      foot("host", btn("Save", { variant: "primary", set: "infra=plan" }));
  }
  function planSteps(d) {
    const a = accountOf(d.account);
    const p = providerOf(a);
    const host = d.newHost ? "br-se1-c" : d.host;
    const steps = [];
    if (d.newHost) { steps.push("Create host " + host + " on " + a.name + " · " + p.sizes.find((s) => s.id === d.size).spec); steps.push("Install the agent on first boot (cloud-init), enrol it"); }
    steps.push("DNS record " + d.domain + " on Cloudflare" + (d.proxied ? ", proxied" : ""));
    if (HOSTS[host] && HOSTS[host].ingress === "tunnel") steps.push("Route the tunnel on " + host + " to " + d.domain);
    steps.push("Publish the manifest: " + Object.keys(d.services).filter((k) => d.services[k]).join(", ") + " on " + host);
    if (d.services.postgres) steps.push("Database and role for " + S.repo + "/" + d.name + "; secrets generated");
    steps.push("Agent applies the manifest, waits for " + d.health);
    return steps;
  }
  function infraPlan() {
    const d = S.draft;
    const steps = planSteps(d);
    const list = steps.map((s) => '<li class="pstep pending"><span class="pdot"></span><span>' + esc(s) + "</span></li>").join("");
    return situation("you", "Revision 1 saved", d.name + " on " + (d.newHost ? "a new host" : d.host) + " · not applied yet", { lg: true }) +
      '<section class="panel"><ol class="psteps">' + list + "</ol></section>" + costLine(d) +
      '<div class="rp-foot">' + btn("Edit…", { variant: "quiet", set: "infra=environment" }) + '<span class="grow"></span>' + btn("Apply", { variant: "primary", set: "infra=provisioning", glyph: "play" }) + "</div>";
  }
  function infraProvisioning() {
    const steps = planSteps(S.draft);
    const n = S.provisioned;
    const list = steps.map((s, i) => '<li class="pstep ' + (i < n ? "passed" : i === n ? "current" : "pending") + '">' + (i < n ? icon("done") : i === n ? dot("working", true) : '<span class="pdot"></span>') + "<span>" + esc(s) + "</span><span class=\"grow\"></span><span class=\"pt\">" + (i < n ? [41, 63, 3, 2, 1, 4, 19][i] + " s" : i === n ? "now" : "") + "</span></li>").join("");
    return situation("working", "Applying", S.draft.name + " on " + (S.draft.newHost ? "br-se1-c" : S.draft.host), { lg: true, age: "0:" + String(n * 9 + 4).padStart(2, "0") }) + '<section class="panel"><ol class="psteps">' + list + "</ol></section>" + '<div class="rp-foot">' + btn("Stop", { variant: "quiet", set: "infra=plan" }) + "</div>";
  }

  function envTable(r) {
    const rows = r.environments.map((e) => {
      const bad = e.status === "failed";
      const H = HOSTS[e.host];
      return '<tr><td>' + dot(bad ? "problem" : "done", !bad) + " " + esc(e.name) + "</td><td>" + mono(e.domain) + "</td><td>" + esc(e.host) + " " + text(H.createdBy === "person" ? "· owned" : "", "quiet") + "</td><td>" + esc("r" + e.revision + (e.applied === e.revision ? "" : " · r" + e.applied + " applied")) + "</td><td>" + esc(bad ? "Failed · " + e.deployed : "Live · " + e.deployed) + "</td><td class=\"acts\">" + (bad ? btn("Try again", { size: "sm", variant: "primary" }) : "") + "</td></tr>";
    }).join("");
    return '<table class="table rp-table"><thead><tr><th>Environment</th><th>Domain</th><th>Host</th><th>Revision</th><th>State</th><th></th></tr></thead><tbody>' + rows + "</tbody></table>";
  }
  function infraLive(r, failed) {
    const prod = r.environments.find((e) => e.name === "production") || r.environments[0];
    const H = HOSTS[prod.host];
    const A = accountOf(H.account);
    const da = DOMAIN_ACCOUNTS.find((x) => x.id === r.domainAccount);
    const sit = failed ? situation("problem", "Needs attention", "production failed its health check · " + prod.host + " kept the last tree", { lg: true }) : situation("done", "Live", r.environments.map((e) => e.name).join(" and "), { lg: true, age: "deployed " + prod.deployed });
    const svc = '<span class="svcs">' + SERVICES.filter((s) => r.services[s.id]).map((s) => '<span class="svc">' + icon(s.glyph) + esc(s.name) + dot(failed && s.id === "api" ? "problem" : "done") + "</span>").join("") + "</span>";
    const others = projectsOn(prod.host).filter((k) => k !== r.key);
    return '<div class="rp-live-head">' + sit + '<span class="grow"></span>' + btn("Edit Environment…", { size: "sm", set: "infra=environment" }) + btn("Add an Environment…", { size: "sm", glyph: "plus", set: "infra=provider" }) + "</div>" +
      (failed ? group("", [line('<div class="fail">' + icon("problem") + "<div><b>GET https://" + esc(prod.domain) + "/healthz → 502</b> for 60 s after the switch; the agent kept a9f2c40. The run that shipped " + esc(prod.tree) + " is TP-1702; its logs are on the ticket.</div>" + btn("Open TP-1702", { size: "sm", glyph: "external" }) + "</div>")]) : "") +
      '<h3 class="zone-title">Environments</h3><section class="panel pad0">' + envTable(r) + "</section>" +
      group("Where production runs", [row("Provider", dot(checkRole(A), A.check === "ok") + " " + text(A.name) + " " + text(A.region, "quiet")), row("Host", mono(prod.host) + " " + text(H.spec, "quiet") + (others.length ? " " + text("· shared with " + others.join(", "), "quiet") : "")), row("Agent", text(H.agent + " · heartbeat " + H.heartbeat)), row("Services", svc), row("Domain", mono(prod.domain) + " " + text("· " + da.name + ", proxied", "quiet")), row("Rollout", text("health /healthz · drain 15 s"))]) +
      group("Cost", [row("This project", text(H.price ? "≈ R$ 34/mo · a third of " + prod.host : "your machine")), row("Host", text(H.price ? H.price + " · " + projectsOn(prod.host).length + " projects · " + PRICES_AS_OF : "owned, no charge"))]);
  }

  function infraSection(r) {
    const inf = infraOf(r);
    if (inf === "none") return infraNone();
    if (inf === "provider") return infraProvider();
    if (inf === "host") return infraHost();
    if (inf === "environment") return infraEnvironment();
    if (inf === "plan") return infraPlan();
    if (inf === "provisioning") return infraProvisioning();
    return infraLive(r, inf === "failed");
  }

  function reposPage() {
    const r = repo();
    const body = S.section === "source" ? sourceSection(r) : S.section === "linear" ? linearSection(r) : S.section === "workflow" ? workflowSection(r) : S.section === "review" ? reviewSection(r) : infraSection(r);
    const title = '<div class="rp-title"><h2>' + esc(r.name) + "</h2>" + situation(r.state === "problem" ? "problem" : r.state, r.state === "done" ? "Flowing" : r.state === "idle" ? "Paused by you" : r.state === "problem" ? "Needs attention" : "Waiting on you", r.state === "done" ? r.running + " working, " + r.queue + " queued" : r.state === "idle" ? "since Saturday" : r.state === "problem" ? "a deploy failed" : "no environment yet") + '<span class="grow"></span>' + btn(r.state === "idle" ? "Resume" : "Pause", { size: "sm", glyph: r.state === "idle" ? "play" : "pause" }) + iconBtn("more", "More") + "</div>";
    return '<div class="rp">' + repoList() + '<div class="rp-main">' + title + '<div class="rp-split">' + sectionMenu() + '<div class="rp-content" data-section="' + S.section + '">' + body + "</div></div></div></div>";
  }

  /* ---------- Settings › Infrastructure: Hosts and Domains ---------- */
  function settingsMenu() {
    return '<nav class="rp-sections st-sections" aria-label="Settings sections">' + SETTINGS_SECTIONS.map((s) => '<button type="button" class="nav-row"' + (S.settingsSection === s[0] ? ' aria-current="page"' : "") + ' data-set="settingsSection=' + s[0] + '">' + icon(s[2]) + '<span class="label">' + esc(s[1]) + "</span>" + (s[0] === "infrastructure" && S.pool !== "empty" ? '<span class="count role-problem">1</span>' : "") + "</button>").join("") + "</nav>";
  }
  function accountCard(a, kind) {
    const hosts = kind === "host" ? hostsOf(a.id) : [];
    const fact = kind === "host" ? (a.provider === "owned" ? (hosts.length ? hosts.length + (hosts.length === 1 ? " machine" : " machines") : "") : hosts.length ? hosts.length + (hosts.length === 1 ? " host" : " hosts") : "") : a.zones.length + " zones";
    const legend = a.check === "refused" ? dot("problem") + esc("Refused · " + a.checkedAt) : a.check === "ok" ? dot("done", true) + esc("Checked " + a.checkedAt) : hosts.length ? dot("done", true) + esc("Enrolled") : dot("idle") + esc("No machine yet");
    return '<button type="button" class="ini-item list-card"' + (S.poolSel === a.id ? ' aria-selected="true"' : "") + ' data-set="poolSel=' + a.id + '"><span class="top"><span class="ident">' + esc(a.name) + '</span><span class="n">' + esc(fact) + '</span></span><span class="legend"><span>' + legend + "</span></span></button>";
  }
  function hostRow(h) {
    const H = HOSTS[h];
    const on = projectsOn(h);
    return line('<span class="act">' + dot("done", true) + "<b>" + esc(h) + "</b><span>" + esc(H.spec) + '</span><span class="quiet">' + esc(on.length ? on.join(", ") : "nothing yet") + '</span><span class="grow"></span>' + text((H.createdBy === "person" ? "enrolled " + H.enrolled : H.price) + " · " + H.heartbeat, "quiet") + "</span>");
  }
  function providerDetail(a) {
    const p = providerOf(a);
    const hosts = hostsOf(a.id);
    const owned = a.provider === "owned";
    const sit = owned ? situation(hosts.length ? "done" : "idle", hosts.length ? hosts.length + (hosts.length === 1 ? " machine" : " machines") : "No machine yet", hosts.length ? "every one with a heartbeat" : "") : situation(checkRole(a), checkWord(a), a.checkedAt, { waits: a.reason || "" });
    const access = owned ? [] : [group("Access", p.credentialFields.map((f) => row(f[1], mono(a.secret) + " " + btn("Replace…", { size: "sm" }), { error: a.check === "refused" && f[0] === "api_key" ? a.reason : "" })).concat([row("Default region", pop(a.region)), row("Last check", text(checkWord(a) + " " + a.checkedAt) + " " + btn("Check again", { size: "sm", variant: "quiet" }))]))];
    const hostsGroup = group(owned ? "Machines" : "Hosts", hosts.length ? hosts.map(hostRow) : [line(text(owned ? "Boot a machine with the user-data Add a machine… gives you; it appears here when its agent enrols." : "No host yet", "quiet"))], { action: owned ? btn("Add a machine…", { size: "sm", glyph: "plus", set: "pool=machine" }) : "" });
    return '<div class="st-detail"><div class="rp-title"><h2>' + esc(a.name) + "</h2>" + sit + '<span class="grow"></span>' + (owned ? "" : btn("Remove…", { size: "sm", variant: "destructive", disabled: hosts.length > 0 })) + "</div>" + access.join("") + hostsGroup + "</div>";
  }
  function domainDetail(a) {
    const p = DOMAIN_PROVIDERS[a.provider];
    const zones = a.zones.map((z) => line('<span class="act">' + icon("globe") + "<b>" + esc(z) + '</b><span class="quiet">' + esc(REPOS.filter((r) => r.environments.some((e) => e.domain.endsWith(z))).map((r) => r.key).join(", ") || "no environment yet") + "</span></span>"));
    return '<div class="st-detail"><div class="rp-title"><h2>' + esc(a.name) + "</h2>" + situation(checkRole(a), checkWord(a), a.checkedAt) + '<span class="grow"></span>' + btn("Remove…", { size: "sm", variant: "destructive", disabled: true }) + "</div>" +
      group("Access", p.credentialFields.map((f) => row(f[1], mono(a.secret) + " " + btn("Replace…", { size: "sm" }))).concat([row("Last check", text(checkWord(a) + " " + a.checkedAt) + " " + btn("Check again", { size: "sm", variant: "quiet" }))])) +
      group("Zones", zones) + "</div>";
  }
  function poolEmpty() {
    return '<div class="rp-empty"><div class="empty"><span class="glyph-wrap">' + icon("cloud") + '</span><h3>No provider</h3><p>A host provider is an account Symphony creates machines on; a domain provider owns a domain’s DNS. Repos pick from this pool.</p>' + btn("Add a Host Provider…", { variant: "primary", glyph: "plus", set: "pool=adding" }) + " " + btn("Add a Domain Provider…", { glyph: "plus", set: "pool=domain" }) + "</div></div>";
  }
  function credentialRows(p) {
    return p.credentialFields.map((f) => row(f[1], field("", { type: "password", placeholder: "Pasted here, kept in Symphony’s store", width: 280 })));
  }
  function addSheet(checking) {
    const kinds = ["magalu", "locaweb"].map((id) => { const k = PROVIDERS[id]; return '<button type="button" class="kcard' + (S.addKind === id ? " on" : "") + '" data-set="addKind=' + id + '" aria-pressed="' + (S.addKind === id) + '">' + icon(k.glyph) + "<b>" + esc(k.name) + "</b><span>driver " + esc(k.driver) + "</span></button>"; }).join("");
    const k = PROVIDERS[S.addKind];
    const checks = [["Credential", "accepted", "done"], ["Regions", k.regions.length + " · " + k.regions[0], "done"], ["Sizes", k.sizes.length + ", from " + k.sizes[0].price, "done"], ["Quota", "10 instances, 0 used", "working"]];
    const body = checking ? '<ol class="psteps">' + checks.map((c, i) => '<li class="pstep ' + (i < 3 ? "passed" : i === 3 ? "current" : "pending") + '">' + (i < 3 ? icon(c[2]) : dot("working", true)) + "<span><b>" + esc(c[0]) + "</b> · " + esc(c[1]) + "</span></li>").join("") + "</ol>" :
      '<div class="kgrid">' + kinds + "</div>" + group("", [row("Name", field(k.name.split(" ")[0] + " · main", { width: 280 }))].concat(credentialRows(k)).concat([row("Default region", pop(k.regions[0]))]));
    return '<div class="sheet-scrim rp-scrim"><div class="sheet"><div class="sheet-head"><h2>' + (checking ? "Checking " + esc(k.name) : "Add a host provider") + "</h2>" + iconBtn("close", "Close", { set: "pool=pool" }) + '</div><div class="sheet-body">' + body + '</div><div class="sheet-foot">' + btn("Cancel", { variant: "quiet", set: "pool=pool" }) + (checking ? btn("Add", { variant: "primary", disabled: true }) : btn("Check and Add", { variant: "primary", set: "pool=checking" })) + "</div></div></div>";
  }
  function domainSheet() {
    const k = DOMAIN_PROVIDERS.cloudflare;
    return '<div class="sheet-scrim rp-scrim"><div class="sheet"><div class="sheet-head"><h2>Add a domain provider</h2>' + iconBtn("close", "Close", { set: "pool=pool" }) + '</div><div class="sheet-body"><div class="kgrid"><button type="button" class="kcard on" aria-pressed="true">' + icon(k.glyph) + "<b>" + esc(k.name) + "</b><span>driver " + esc(k.driver) + "</span></button></div>" + group("", [row("Name", field("Cloudflare · tonypine", { width: 280 }))].concat(credentialRows(k))) + '</div><div class="sheet-foot">' + btn("Cancel", { variant: "quiet", set: "pool=pool" }) + btn("Check and Add", { variant: "primary", set: "pool=pool&poolSel=cloudflare-tonypine" }) + "</div></div></div>";
  }
  const USER_DATA = "#cloud-config\npackages: [docker.io, caddy]\nruncmd:\n  - curl -fsSL https://symphony.local/agent/install | sh\n  - symphony-agent enrol --token sy_enrol_7Qf…R2 --via tunnel\n";
  function machineSheet() {
    return '<div class="sheet-scrim rp-scrim"><div class="sheet"><div class="sheet-head"><h2>Add a machine</h2>' + iconBtn("close", "Close", { set: "pool=pool" }) + '</div><div class="sheet-body">' +
      group("", [row("Name", field("windows-vm-2", { width: 280 })), row("Enrolment token", mono("sy_enrol_7Qf…R2") + " " + text("one use, expires in 59 min", "quiet"))]) +
      '<h3 class="zone-title">Boot an Ubuntu cloud image with this user-data</h3><pre class="udata">' + esc(USER_DATA) + "</pre>" +
      group("", [line('<span class="act">' + dot("working", true) + "<span>Waiting for the machine to enrol…</span></span>")]) +
      '</div><div class="sheet-foot">' + btn("Close", { variant: "quiet", set: "pool=pool" }) + btn("Copy user-data", { variant: "primary", glyph: "code" }) + "</div></div></div>";
  }
  function settingsPage() {
    const sel = accountOf(S.poolSel) || DOMAIN_ACCOUNTS.find((a) => a.id === S.poolSel) || PROVIDER_ACCOUNTS[0];
    const detail = DOMAIN_ACCOUNTS.some((a) => a.id === sel.id) ? domainDetail(sel) : providerDetail(sel);
    const lists = '<aside class="rp-list"><h3 class="zone-title">Hosts</h3><div class="ini-list">' + PROVIDER_ACCOUNTS.map((a) => accountCard(a, "host")).join("") + '</div><div class="rp-add">' + btn("Add a Host Provider…", { glyph: "plus", size: "sm", set: "pool=adding" }) + "</div>" +
      '<h3 class="zone-title">Domains</h3><div class="ini-list">' + DOMAIN_ACCOUNTS.map((a) => accountCard(a, "domain")).join("") + '</div><div class="rp-add">' + btn("Add a Domain Provider…", { glyph: "plus", size: "sm", set: "pool=domain" }) + "</div></aside>";
    const content = S.pool === "empty" ? poolEmpty() : '<div class="st-pool">' + lists + detail + "</div>";
    const sheet = S.pool === "adding" || S.pool === "checking" ? addSheet(S.pool === "checking") : S.pool === "domain" ? domainSheet() : S.pool === "machine" ? machineSheet() : "";
    return '<div class="rp st"><div class="rp-split st-split">' + settingsMenu() + '<div class="rp-content st-content">' + content + "</div></div>" + sheet + "</div>";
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
    if (S.pool === "checking") { clearTimeout(timer); timer = setTimeout(() => { S.pool = "pool"; S.poolSel = S.addKind === "magalu" ? "magalu-main" : "locaweb-tonypine"; render(); }, 3200); }
    render();
  }
  function tick() {
    timer = setTimeout(() => {
      S.provisioned++;
      if (S.provisioned >= planSteps(S.draft).length) {
        const r = repo(); const d = S.draft;
        const host = d.newHost ? "br-se1-c" : d.host;
        if (d.newHost) HOSTS[host] = { account: d.account, createdBy: "symphony", region: "br-se1", size: d.size, spec: providerOf(accountOf(d.account)).sizes.find((s) => s.id === d.size).spec, price: providerOf(accountOf(d.account)).sizes.find((s) => s.id === d.size).price, ingress: "public_ip", ip: "201.23.4.9", agent: "0.1.4", heartbeat: "1 s ago", mem: 9, disk: 6, up: "2 min" };
        r.environments = r.environments.filter((e) => e.name !== d.name).concat([{ name: d.name, host: host, domain: d.domain, revision: 1, savedBy: "tony", savedAt: "just now", applied: 1, status: "live", tree: "7c1e9a0", deployed: "just now" }]);
        r.services = Object.assign({}, d.services); r.domainAccount = "cloudflare-tonypine";
        r.infra = "live"; S.infra = ""; r.state = "done"; r.status = "Flowing";
        render(); return;
      }
      render(); tick();
    }, 900);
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
  Object.keys(bench).forEach((k) => bench[k].addEventListener("change", () => { if (k === "repo") S.infra = ""; if (k === "pool" && bench.pool.value === "machine") S.poolSel = "owned"; apply(k + "=" + bench[k].value); }));
  function syncBench() {
    bench.page.value = S.page; bench.repo.value = S.repo; bench.section.value = S.section; bench.infra.value = S.infra; bench.pool.value = S.pool;
    document.querySelectorAll(".bench [data-for]").forEach((l) => { l.hidden = l.getAttribute("data-for") !== S.page; });
    $("#bNote").textContent = S.page === "repos" ? "Click through: Add an Environment → provider → host → environment → Save → Apply." : "Add a Host Provider… → Check and Add; Owned → Add a machine… shows the user-data.";
  }
  render();
})();
