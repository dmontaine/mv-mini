// app.js -- a contacts browser on MV Mini's JSON gateway (clients/lua/mvmini_http.lua, at /api/).
// It lists CONTACTS (or those in one city, through the index on CITY), shows a record, and
// edits, adds and deletes records.  Routes are in the address's #: #C1 shows C1, #C1/edit
// edits it, #new adds one.  Every call is plain fetch() of JSON; nothing else is needed.

const API = "/api/CONTACTS";
const FIELDS = ["NAME", "EMAIL", "PHONES", "CITY", "JOINED"];   // names from the file's dictionary
const MULTI = new Set(["PHONES"]);                              // multivalued: a JSON array
const HINTS = { JOINED: "MM/DD/YYYY", PHONES: "one a line" };
const $ = (id) => document.getElementById(id);
const enc = encodeURIComponent;

async function api(method, path, body) {
  const opts = { method, headers: {} };
  if (body !== undefined) {
    opts.headers["Content-Type"] = "application/json";
    opts.body = JSON.stringify(body);
  }
  const r = await fetch(path, opts);
  const data = await r.json().catch(() => ({ error: r.statusText }));
  if (!r.ok) {
    const err = new Error(`${data.error || r.statusText} (${r.status}${data.status ? ", " + data.status : ""})`);
    err.httpStatus = r.status;
    throw err;
  }
  return data;
}

function say(text, isError = false) {
  $("status").textContent = text;
  $("status").className = isError ? "error" : "";
}

function el(tag, { dataset, ...props } = {}, ...children) {
  const e = Object.assign(document.createElement(tag), props);
  Object.assign(e.dataset, dataset);
  e.append(...children);
  return e;
}

// ------------------------------------------------------------------ the list

async function allIds() {
  const city = $("city").value.trim();
  if (city) return (await api("GET", `${API}?field=CITY&value=${enc(city)}`)).ids;
  const ids = [];
  let after = "";
  do {                                    // a page at a time, as the gateway gives them
    const page = await api("GET", `${API}?limit=200&after=${enc(after)}`);
    ids.push(...page.ids);
    after = page.next;
  } while (after);
  return ids;
}

async function loadList() {
  const ids = await allIds();
  const recs = await Promise.all(ids.map((id) => api("GET", `${API}/${enc(id)}`)));
  recs.sort((a, b) => (a.NAME || "").localeCompare(b.NAME || ""));
  $("list").replaceChildren(...recs.map((r) =>
    el("li", {}, el("a", { href: "#" + enc(r._id), dataset: { id: r._id } },
      r.NAME || r._id, el("small", {}, r.CITY || "")))));
  $("count").textContent = recs.length === 1 ? "1 contact" : `${recs.length} contacts`;
  markCurrent();
}

function markCurrent() {
  const id = route().id;
  for (const a of $("list").querySelectorAll("a")) {
    if (a.dataset.id === id) a.setAttribute("aria-current", "page");
    else a.removeAttribute("aria-current");
  }
}

// ------------------------------------------------------------------ one record

async function show(id) {
  const r = await api("GET", `${API}/${enc(id)}`);
  const dl = el("dl", {}, el("dt", {}, "Id"), el("dd", {}, r._id));
  const names = [...FIELDS, ...Object.keys(r).filter((k) => k !== "_id" && !FIELDS.includes(k))];
  for (const name of names) {
    const v = r[name];
    dl.append(el("dt", {}, name), el("dd", {}, Array.isArray(v) ? v.join(", ") : v ?? ""));
  }
  const del = el("button", { type: "button", className: "danger" }, "Delete");
  del.onclick = () => remove(id);
  $("detail").replaceChildren(el("h2", {}, r.NAME || r._id), dl,
    el("div", { className: "buttons" }, el("a", { href: `#${enc(id)}/edit` }, el("button", { type: "button" }, "Edit")), del));
}

async function edit(id) {
  const r = id ? await api("GET", `${API}/${enc(id)}`) : {};
  const form = el("form", { className: "edit" });
  if (!id) form.append(el("label", { htmlFor: "f-id" }, "Id"), el("input", { id: "f-id", name: "_id", required: true }));
  for (const name of FIELDS) {
    const v = r[name];
    const input = MULTI.has(name)
      ? el("textarea", { rows: 3, value: Array.isArray(v) ? v.join("\n") : v ?? "" })
      : el("input", { value: v ?? "" });
    Object.assign(input, { id: "f-" + name, name, placeholder: HINTS[name] || "" });
    form.append(el("label", { htmlFor: input.id }, name), input);
  }
  const cancel = el("button", { type: "button", className: "plain" }, "Cancel");
  cancel.onclick = () => { location.hash = id ? enc(id) : ""; };
  form.append(el("div", { className: "buttons" }, el("button", { type: "submit" }, "Save"), cancel));
  form.onsubmit = (ev) => { ev.preventDefault(); save(id, form).catch((e) => say(e.message, true)); };
  $("detail").replaceChildren(el("h2", {}, id ? "Edit " + (r.NAME || id) : "New contact"), form);
  form.querySelector("input").focus();
}

async function save(id, form) {
  const body = {};
  for (const name of FIELDS) {
    const text = form.elements[name].value.trim();
    body[name] = MULTI.has(name) ? text.split("\n").map((s) => s.trim()).filter(Boolean) : text;
  }
  if (id) {
    await api("PATCH", `${API}/${enc(id)}`, body);         // only these fields, under the record's lock
  } else {
    id = form.elements._id.value.trim();
    try {                                                   // PUT replaces: don't overwrite one
      await api("GET", `${API}/${enc(id)}`);
      throw new Error(`there is already a contact ${id}`);
    } catch (e) {
      if (e.httpStatus !== 404) throw e;
    }
    await api("PUT", `${API}/${enc(id)}`, body);
  }
  say(`Saved ${id}.`);
  await loadList();
  location.hash = enc(id);
}

async function remove(id) {
  if (!confirm(`Delete contact ${id}?`)) return;
  try {
    await api("DELETE", `${API}/${enc(id)}`);
    say(`Deleted ${id}.`);
    location.hash = "";
    await loadList();
  } catch (e) {
    say(e.message, true);
  }
}

// ------------------------------------------------------------------ routes

function route() {
  const h = decodeURIComponent(location.hash.slice(1));
  if (h === "new") return { action: "new" };
  if (h.endsWith("/edit")) return { action: "edit", id: h.slice(0, -5) };
  return { action: h ? "show" : "none", id: h };
}

async function go() {
  const { action, id } = route();
  markCurrent();
  try {
    if (action === "show") await show(id);
    else if (action === "edit") await edit(id);
    else if (action === "new") await edit(null);
    else $("detail").replaceChildren(el("p", { className: "hint" }, "Pick a contact."));
  } catch (e) {
    $("detail").replaceChildren(el("p", { className: "hint" }, "Could not load it."));
    say(e.message, true);
  }
}

window.addEventListener("hashchange", go);
$("new").onclick = () => { location.hash = "new"; };
$("search").onsubmit = (ev) => { ev.preventDefault(); loadList().catch((e) => say(e.message, true)); };
loadList().then(go).catch((e) => say(e.message, true));
