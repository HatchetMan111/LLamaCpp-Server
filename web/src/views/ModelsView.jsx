import React, { useCallback, useEffect, useRef, useState } from "react";
import { api, fmtBytes } from "../api.js";

export default function ModelsView({ status, onRefresh }) {
  const [data, setData] = useState(null);
  const [error, setError] = useState(null);
  const [url, setUrl] = useState("");
  const [filename, setFilename] = useState("");
  const [job, setJob] = useState(null);
  const [busy, setBusy] = useState(false);
  const jobTimer = useRef(null);

  const load = useCallback(async () => {
    try {
      const result = await api("GET", "/api/models");
      setData(result);
      setError(null);
    } catch (err) {
      setError(String(err.message || err));
    }
  }, []);

  useEffect(() => {
    load();
  }, [load]);

  useEffect(() => () => clearInterval(jobTimer.current), []);

  const watchJob = useCallback(
    (jobId, onDone) => {
      clearInterval(jobTimer.current);
      jobTimer.current = setInterval(async () => {
        try {
          const info = await api("GET", `/api/jobs/${jobId}`);
          setJob(info);
          if (info.state !== "running") {
            clearInterval(jobTimer.current);
            setBusy(false);
            load();
            onRefresh?.();
            onDone?.(info);
          }
        } catch (err) {
          clearInterval(jobTimer.current);
          setBusy(false);
          setError(String(err.message || err));
        }
      }, 900);
    },
    [load, onRefresh],
  );

  const startDownload = useCallback(
    async (targetUrl, targetName) => {
      setError(null);
      setJob(null);
      setBusy(true);
      try {
        const res = await api("POST", "/api/models/download", { url: targetUrl, filename: targetName || "" });
        watchJob(res.job, (info) => {
          if (info.state === "done") {
            // Nach dem Download direkt aktivieren – spart einen Klick.
            activate(info.label || res.filename).catch(() => {});
          }
        });
      } catch (err) {
        setBusy(false);
        setError(String(err.message || err));
      }
    },
    [watchJob],
  );

  const activate = useCallback(
    async (name) => {
      setError(null);
      setJob(null);
      setBusy(true);
      try {
        const res = await api("POST", "/api/models/activate", { filename: name });
        watchJob(res.job);
      } catch (err) {
        setBusy(false);
        setError(String(err.message || err));
      }
    },
    [watchJob],
  );

  const remove = useCallback(
    async (name) => {
      if (!window.confirm(`Modell „${name}“ löschen?`)) return;
      try {
        await api("DELETE", `/api/models/${encodeURIComponent(name)}`);
        await load();
        onRefresh?.();
      } catch (err) {
        setError(String(err.message || err));
      }
    },
    [load, onRefresh],
  );

  const models = data?.models || [];
  const suggestions = data?.suggestions || [];

  return (
    <div className="stack">
      {error && <div className="banner error">{error}</div>}

      {job && (
        <div className={`banner ${job.state === "error" ? "error" : job.state === "done" ? "ok" : "info"}`}>
          <div className="job-line">
            <strong>{job.kind === "download" ? "Download" : "Aktivierung"}:</strong> {job.label} – {job.message}
          </div>
          <div className="progress">
            <div className="progress-fill" style={{ width: `${job.percent || 0}%` }} />
          </div>
        </div>
      )}

      <section className="card">
        <div className="card-head">
          <h2>Installierte Modelle</h2>
          <button className="btn ghost" onClick={load} disabled={busy}>
            ↻ Neu laden
          </button>
        </div>
        {models.length === 0 ? (
          <p className="muted">Noch keine GGUF-Dateien in {data?.models_dir || "models/"}.</p>
        ) : (
          <table className="table">
            <thead>
              <tr>
                <th>Datei</th>
                <th>Größe</th>
                <th>Status</th>
                <th />
              </tr>
            </thead>
            <tbody>
              {models.map((model) => {
                const active = data?.active === model.name;
                return (
                  <tr key={model.name} className={active ? "row-active" : ""}>
                    <td className="mono">{model.name}</td>
                    <td>{fmtBytes(model.size)}</td>
                    <td>{active ? <span className="badge ok">aktiv</span> : <span className="badge">bereit</span>}</td>
                    <td className="row-actions">
                      <button className="btn small" disabled={busy || active} onClick={() => activate(model.name)}>
                        {active ? "läuft" : "Aktivieren"}
                      </button>
                      <button className="btn small danger" disabled={busy || active} onClick={() => remove(model.name)}>
                        Löschen
                      </button>
                    </td>
                  </tr>
                );
              })}
            </tbody>
          </table>
        )}
      </section>

      <section className="card">
        <div className="card-head">
          <h2>Modell herunterladen</h2>
        </div>
        <div className="field-grid">
          <label className="field">
            <span>GGUF-URL (HuggingFace)</span>
            <input
              type="url"
              value={url}
              placeholder="https://huggingface.co/…/resolve/main/…gguf"
              onChange={(event) => setUrl(event.target.value)}
              disabled={busy}
            />
          </label>
          <label className="field">
            <span>Dateiname (optional)</span>
            <input
              type="text"
              value={filename}
              placeholder="wird aus der URL abgeleitet"
              onChange={(event) => setFilename(event.target.value)}
              disabled={busy}
            />
          </label>
        </div>
        <div className="row-actions start">
          <button className="btn primary" onClick={() => startDownload(url, filename)} disabled={busy || !url.trim()}>
            ⬇ Herunterladen
          </button>
        </div>

        <h3 className="subhead">Vorschläge</h3>
        <div className="suggestions">
          {suggestions.map((item) => (
            <button
              key={item.url}
              className="suggestion"
              onClick={() => startDownload(item.url, item.filename)}
              disabled={busy}
            >
              {item.label}
            </button>
          ))}
        </div>
        <p className="muted small">
          Modelle landen in <code>{data?.models_dir || "models/"}</code>. Nach dem Download wird automatisch aktiviert.
        </p>
      </section>
    </div>
  );
}
