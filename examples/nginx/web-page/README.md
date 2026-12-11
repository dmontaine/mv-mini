# web-page: a contacts browser on the gateway

nginx serves `html/` (`index.html`, `app.js`, `style.css`, no build step and no libraries)
and the gateway at `/api/` from the same origin, so the page needs no CORS. Run it and open
the page:

```sh
KEEP_RUNNING=1 examples/nginx/web-page/run.sh     # then http://127.0.0.1:8142/ ; Ctrl-C stops it
```

## A walk through it

* **The list** (left) is every id of CONTACTS, a page at a time
  (`GET /api/CONTACTS?limit=200&after=ID` until `next` is null), then each record
  (`GET /api/CONTACTS/ID`), sorted by name.
* **City** finds through the index on CITY: `GET /api/CONTACTS?field=CITY&value=Paris`.
* **A contact** (`#C2` in the address) shows its fields by their dictionary names. JOINED is
  stored as a day number and shown as `07/04/2025`, because the dictionary's `D4/`
  conversion runs in the gateway.
* **Edit** (`#C2/edit`) and **Save** sends `PATCH /api/CONTACTS/C2` with the fields, which the
  gateway writes under the record's lock. PHONES, a multivalued field, is a JSON array, one
  line each in the form. A date the conversion cannot read comes back as 400 with the reason,
  shown under the page.
* **New contact** checks that the id is free (404), then sends `PUT`. **Delete** asks first,
  then sends `DELETE`.

`run.sh` checks the page and its Content-Security-Policy, then every API call the page makes,
with curl. With Chrome or Chromium installed it also renders the page headless
(`--dump-dom`) and checks that the list, a contact (`#C2`) and the edit form (`#C4/edit`) are
drawn from the data.

Put access control in front of both `location`s (see access-control/): whoever can load the
page can call the API.
