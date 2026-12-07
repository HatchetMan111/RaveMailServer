import { useCallback, useEffect, useMemo, useRef, useState } from "react";

const TOKEN_KEY = "rave-control-token";

/* ── API ────────────────────────────────────────────────────────────────── */

class ApiError extends Error {
  constructor(message, status, detail) {
    super(message);
    this.status = status;
    this.detail = detail;
  }
}

async function api(path, { token, method = "GET", body } = {}) {
  const res = await fetch(path, {
    method,
    headers: {
      ...(token ? { Authorization: `Bearer ${token}` } : {}),
      ...(body ? { "Content-Type": "application/json" } : {}),
    },
    body: body ? JSON.stringify(body) : undefined,
  });
  const text = await res.text();
  let data = null;
  try {
    data = text ? JSON.parse(text) : null;
  } catch {
    data = { raw: text };
  }
  if (!res.ok) {
    throw new ApiError(data?.error || `HTTP ${res.status}`, res.status, data);
  }
  return data;
}

/* ── Kleine Bausteine ───────────────────────────────────────────────────── */

function Badge({ ok, children }) {
  return <span className={`badge ${ok ? "ok" : "bad"}`}>{children}</span>;
}

function Card({ title, action, children, className = "" }) {
  return (
    <section className={`card ${className}`}>
      <header>
        <h2>{title}</h2>
        {action}
      </header>
      {children}
    </section>
  );
}

function Spinner() {
  return <span className="spinner" aria-label="lädt" />;
}

function Toast({ toast, onClose }) {
  if (!toast) return null;
  return (
    <div className={`toast ${toast.kind}`} role="status">
      <div>
        <strong>{toast.title}</strong>
        {toast.text && <pre>{toast.text}</pre>}
      </div>
      <button onClick={onClose} aria-label="schließen">×</button>
    </div>
  );
}

/* ── Login ──────────────────────────────────────────────────────────────── */

function Login({ onToken }) {
  const [value, setValue] = useState("");
  const [error, setError] = useState("");
  const [busy, setBusy] = useState(false);

  async function submit(e) {
    e.preventDefault();
    setBusy(true);
    setError("");
    try {
      await api("/api/overview", { token: value.trim() });
      onToken(value.trim());
    } catch (err) {
      setError(err.status === 401 ? "Token nicht akzeptiert." : `Fehler: ${err.message}`);
    } finally {
      setBusy(false);
    }
  }

  return (
    <div className="login-wrap">
      <form className="card login" onSubmit={submit}>
        <div className="logo">📮</div>
        <h1>Rave Control</h1>
        <p className="muted">
          Status und Verwaltung deines Rave-Containers. Der Token steht am Ende der
          Installation und in <code>/etc/rave-control/token</code>.
        </p>
        <label>
          Zugangs-Token
          <input
            type="password"
            value={value}
            onChange={(e) => setValue(e.target.value)}
            placeholder="32 Hex-Zeichen"
            autoFocus
            autoComplete="off"
          />
        </label>
        {error && <p className="error">{error}</p>}
        <button className="primary" disabled={busy || value.trim().length < 8}>
          {busy ? <Spinner /> : null} Anmelden
        </button>
      </form>
    </div>
  );
}

/* ── Hauptansicht ───────────────────────────────────────────────────────── */

export default function App() {
  const [token, setToken] = useState(() => localStorage.getItem(TOKEN_KEY) || "");
  const [data, setData] = useState(null);
  const [error, setError] = useState("");
  const [loading, setLoading] = useState(false);
  const [toast, setToast] = useState(null);
  const [logUnit, setLogUnit] = useState("rave");
  const [logs, setLogs] = useState([]);
  const timer = useRef(null);

  const load = useCallback(async () => {
    if (!token) return;
    setLoading(true);
    try {
      const overview = await api("/api/overview", { token });
      setData(overview);
      setError("");
    } catch (err) {
      if (err.status === 401) {
        localStorage.removeItem(TOKEN_KEY);
        setToken("");
        setError("Token abgelaufen oder falsch – bitte neu anmelden.");
      } else {
        setError(`${err.message}${err.detail ? ` (${JSON.stringify(err.detail)})` : ""}`);
      }
    } finally {
      setLoading(false);
    }
  }, [token]);

  const loadLogs = useCallback(async () => {
    if (!token) return;
    try {
      const res = await api(`/api/logs?unit=${encodeURIComponent(logUnit)}`, { token });
      setLogs(res.lines || []);
    } catch (err) {
      setLogs([`Logs konnten nicht geladen werden: ${err.message}`]);
    }
  }, [token, logUnit]);

  useEffect(() => {
    if (!token) return undefined;
    load();
    clearInterval(timer.current);
    timer.current = setInterval(load, 15000);
    return () => clearInterval(timer.current);
  }, [token, load]);

  useEffect(() => {
    if (!token) return undefined;
    loadLogs();
    const t = setInterval(loadLogs, 10000);
    return () => clearInterval(t);
  }, [token, loadLogs]);

  function storeToken(t) {
    localStorage.setItem(TOKEN_KEY, t);
    setToken(t);
  }

  function logout() {
    localStorage.removeItem(TOKEN_KEY);
    setToken("");
    setData(null);
  }

  async function action(name) {
    setToast(null);
    try {
      const res = await api("/api/action", { token, method: "POST", body: { action: name } });
      setToast({ kind: "ok", title: res.label || name, text: res.stdout || "" });
      load();
      loadLogs();
    } catch (err) {
      setToast({
        kind: "bad",
        title: `${name} fehlgeschlagen`,
        text: [err.message, err.detail?.stderr, err.detail?.stdout].filter(Boolean).join("\n"),
      });
    }
  }

  if (!token) return <Login onToken={storeToken} />;

  const services = data?.services || [];
  const allOk = services.length > 0 && services.every((s) => s.active) && data?.health?.ok;

  return (
    <div className="shell">
      <header className="topbar">
        <div className="brand">
          <span className="logo">📮</span>
          <div>
            <strong>Rave Control</strong>
            <span className="muted">
              {data ? `Rave ${data.installed_version || "?"}` : "verbinde …"}
              {data?.domain ? ` · ${data.domain}` : ""}
            </span>
          </div>
        </div>
        <div className="topbar-actions">
          {data && <Badge ok={allOk}>{allOk ? "alles läuft" : "Problem"}</Badge>}
          {loading && <Spinner />}
          <button onClick={load} className="ghost" title="Jetzt aktualisieren">↻</button>
          {data && (
            <a className="ghost" href={`http://${location.hostname}:${data.rave_port || 3001}`} target="_blank" rel="noreferrer">
              Webmail öffnen ↗
            </a>
          )}
          <button onClick={logout} className="ghost">Abmelden</button>
        </div>
      </header>

      {error && <div className="banner bad">{error}</div>}

      <main className="grid">
        <Card title="Dienste" className="span2">
          <ul className="services">
            {services.map((s) => (
              <li key={s.unit}>
                <Badge ok={s.active}>{s.state}</Badge>
                <div className="svc-text">
                  <strong>{s.unit}</strong>
                  <span className="muted">{s.description || "—"}</span>
                </div>
                <span className="muted small">{s.enabled ? "autostart" : "kein autostart"}</span>
                {(s.unit === "rave" || s.unit === "dovecot" || s.unit === "tika") && (
                  <button className="ghost" onClick={() => action(`restart-${s.unit}`)}>
                    neu starten
                  </button>
                )}
              </li>
            ))}
            {services.length === 0 && <li className="muted">keine Daten</li>}
          </ul>
          <div className="health">
            <Badge ok={data?.health?.ok}>{data?.health?.ok ? "Health ok" : "Health fehlt"}</Badge>
            <code>{data?.health?.raw ? JSON.stringify(data.health.raw) : data?.health?.error || "—"}</code>
          </div>
        </Card>

        <Card title="Benutzer">
          <ul className="users">
            {(data?.users || []).map((u) => (
              <li key={u.login}>
                <strong>{u.login}</strong>
                <span className="muted small">
                  Mail {u.mail} · Rave {u.rave}
                </span>
                {(data?.admins || []).includes(u.login) && <Badge ok>admin</Badge>}
              </li>
            ))}
            {(!data?.users || data.users.length === 0) && <li className="muted">noch keine Benutzer</li>}
          </ul>
          <NewUser token={token} onDone={() => { load(); setToast({ kind: "ok", title: "Benutzer angelegt" }); }} onError={setToast} />
        </Card>

        <Card title="Speicher">
          <dl className="disk">
            <div><dt>Container</dt><dd>{data?.disk?.root?.used} / {data?.disk?.root?.total}</dd></div>
            <div><dt>belegt</dt><dd>{data?.disk?.root?.percent ?? "—"} %</dd></div>
            <div><dt>Mail</dt><dd>{data?.disk?.mail || "—"}</dd></div>
            <div><dt>Rave-Daten</dt><dd>{data?.disk?.data || "—"}</dd></div>
          </dl>
          <div className="bar"><span style={{ width: `${Math.min(data?.disk?.root?.percent || 0, 100)}%` }} /></div>
        </Card>

        <Card title="Wartung" className="span2">
          <div className="actions">
            <button onClick={() => action("rave-update")}>Rave aktualisieren</button>
            <button onClick={() => action("restart-rave")}>Rave neu starten</button>
            <button onClick={() => action("restart-dovecot")}>Dovecot neu starten</button>
            {data?.tika && <button onClick={() => action("restart-tika")}>Tika neu starten</button>}
          </div>
          <p className="muted small">
            Update nutzt <code>rave-admin update</code>: Version geprüft, Datenbanken gesichert,
            bei Fehlschlag automatischer Rückfall (<code>rave-admin rollback</code>).
          </p>
        </Card>

        <Card
          title="Logs"
          className="span2"
          action={
            <select value={logUnit} onChange={(e) => setLogUnit(e.target.value)}>
              <option value="rave">rave</option>
              <option value="dovecot">dovecot</option>
              <option value="tika">tika</option>
              <option value="rave-control">rave-control</option>
            </select>
          }
        >
          <pre className="logs">{logs.length ? logs.join("\n") : "keine Zeilen"}</pre>
        </Card>
      </main>

      <footer className="muted small">
        Rave Control · MIT · <code>rave-admin help</code> im Container für alle Kommandos
      </footer>

      <Toast toast={toast} onClose={() => setToast(null)} />
    </div>
  );
}

/* ── Benutzer anlegen ───────────────────────────────────────────────────── */

function NewUser({ token, onDone, onError }) {
  const [open, setOpen] = useState(false);
  const [login, setLogin] = useState("");
  const [password, setPassword] = useState("");
  const [admin, setAdmin] = useState(false);
  const [busy, setBusy] = useState(false);

  const valid = useMemo(
    () => /^[a-z0-9][a-z0-9._%+-]*@[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$/.test(login.trim().toLowerCase()),
    [login]
  );

  async function submit(e) {
    e.preventDefault();
    setBusy(true);
    try {
      const res = await api("/api/users", {
        token,
        method: "POST",
        body: { login: login.trim().toLowerCase(), password, admin },
      });
      if (res.stderr) {
        onError({ kind: "bad", title: "rave-admin meldet", text: res.stderr });
      } else {
        setLogin("");
        setPassword("");
        setAdmin(false);
        setOpen(false);
        onDone();
      }
    } catch (err) {
      onError({
        kind: "bad",
        title: err.message,
        text: [err.detail?.stderr, err.detail?.stdout].filter(Boolean).join("\n"),
      });
    } finally {
      setBusy(false);
    }
  }

  if (!open) {
    return (
      <button className="ghost add-user" onClick={() => setOpen(true)}>
        + Benutzer anlegen
      </button>
    );
  }
  return (
    <form className="new-user" onSubmit={submit}>
      <input
        type="email"
        placeholder="anna@example.com"
        value={login}
        onChange={(e) => setLogin(e.target.value)}
        autoFocus
      />
      <input
        type="password"
        placeholder="Passwort (min. 10 Zeichen)"
        value={password}
        onChange={(e) => setPassword(e.target.value)}
      />
      <label className="check">
        <input type="checkbox" checked={admin} onChange={(e) => setAdmin(e.target.checked)} />
        Administrator
      </label>
      <div className="row">
        <button className="primary" disabled={!valid || password.length < 10 || busy}>
          {busy ? <Spinner /> : null} Anlegen
        </button>
        <button type="button" className="ghost" onClick={() => setOpen(false)}>Abbrechen</button>
      </div>
    </form>
  );
}
