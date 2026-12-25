// Placeholders are replaced by the authenticated Stremio UI vhost.
// Keep this as a static template: nginx `return` would run before auth_request.
window.__kanidmUser = "__KANIDM_ID__"
  ? { id: "__KANIDM_ID__", name: "__KANIDM_NAME__" }
  : null;
