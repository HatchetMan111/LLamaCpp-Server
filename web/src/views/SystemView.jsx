import React, { useCallback, useEffect, useState } from "react";
import { api, fmtBytes, fmtDuration } from "../api.js";

export default function SystemView({ status, onRefresh }) {
  const [logUnit, setLogUnit] = useState("llama-server");
  const [logText, setLogText] = useState("");
  const [logError, setLogError] = useState(null);
  const [restarting, setRestarting] = useState(false);
  const [message, setMessage] = useState(null);

  const loadLogs = useCallback(async (unit) => {
    try {
      const data = await api("GET", `/api/logs?unit=${encodeURIComponent(unit)}&lines=120`);
      setLogText(data.text || "");
      setLogError(null);
    } catch (err) {
      setLogError(String(err.message || err));
    }
  }, []);

  useEffect(() => {
    loadLogs(logUnit);
  }, [logUnit, loadLogs]);

  const restart = useCallback(async () => {
    setRestarting(true);
    setMessage(null);
    try {
      const res = await api("POST", "/api/server/restart");
      setMessage(`Neustart angestoßen (Job ${res.job}) – Modell wird erneut geladen …`);
      const timer = setInterval(async () => {
        try {
          const info = await api("GET", `/api/jobs/${res.job}`);
          if (info.state !== "running") {
            clearInterval(timer);
            setRestarting(false);
            setMessage(info.message);
            onRefresh?.();
            loadLogs(logUnit);
          }
        } catch {
          clearInterval(timer);
          setRestarting(false);
        }
      }, 1500);
    } catch (err) {
      setRestarting(false);
      setMessage(`Neustart fehlgeschlagen: ${err.message || err}`);
    }
  }, [loadLogs, logUnit, onRefresh]);

  const system = status?.system;
  const llama = status?.llama;
  const memUsed = system ? system.mem_total - system.mem_available : 0;
  const memPercent = system && system.mem_total ? Math.round((memUsed / system.mem_total) * 100) : 0;
  const diskUsed = system ? system.disk_total - system.disk_free : 0;
  const diskPercent = system && system.disk_total ? Math.round((diskUsed / system.disk_total) * 100) : 0;

  return (
    <div className="stack">
      {message && <div className="banner info">{message}</div>}

      <section className="card">
        <div className="card-head">
          <h2>llama-server</h2>
          <button className="btn" onClick={restart} disabled={restarting}>
            {restarting ? "startet …" : "↻ Neu starten"}
          </button>
        </div>
        <dl className="kv">
          <dt>Status</dt>
          <dd>{llama?.healthy ? <span className="badge ok">gesund</span> : <span className="badge down">offline</span>}</dd>
          <dt>Adresse</dt>
          <dd className="mono">{llama?.base || "–"}</dd>
          <dt>Version</dt>
          <dd className="mono">{llama?.version?.version || "–"}{llama?.version?.build ? ` (build ${llama.version.build})` : ""}</dd>
          <dt>Laufzeit</dt>
          <dd>{fmtDuration(llama?.uptime)}</dd>
          <dt>Aktives Modell</dt>
          <dd className="mono">{status?.active_model?.file || "keines"}</dd>
          <dt>Kontext</dt>
          <dd>{llama?.n_ctx || status?.config?.ctx || "–"} Tokens</dd>
        </dl>
      </section>

      <section className="card">
        <div className="card-head">
          <h2>Ressourcen</h2>
        </div>
        <div className="meter-row">
          <span>RAM</span>
          <div className="meter">
            <div className="meter-fill" style={{ width: `${memPercent}%` }} />
          </div>
          <span className="mono small">
            {fmtBytes(memUsed)} / {fmtBytes(system?.mem_total)} ({memPercent}%)
          </span>
        </div>
        <div className="meter-row">
          <span>Disk</span>
          <div className="meter">
            <div className="meter-fill" style={{ width: `${diskPercent}%` }} />
          </div>
          <span className="mono small">
            {fmtBytes(diskUsed)} / {fmtBytes(system?.disk_total)} ({diskPercent}%)
          </span>
        </div>
        <dl className="kv">
          <dt>CPU</dt>
          <dd>{system?.cpu_count || "–"} Kerne · Last {system?.load?.join(" / ") || "–"}</dd>
          <dt>Host</dt>
          <dd className="mono">{system?.hostname} · {system?.kernel}</dd>
          <dt>Threads</dt>
          <dd>{status?.config?.threads || "–"}</dd>
        </dl>
      </section>

      <section className="card">
        <div className="card-head">
          <h2>Logs</h2>
          <div className="row-actions">
            <select value={logUnit} onChange={(event) => setLogUnit(event.target.value)}>
              <option value="llama-server">llama-server</option>
              <option value="llamacpp-manager">llamacpp-manager</option>
            </select>
            <button className="btn ghost" onClick={() => loadLogs(logUnit)}>
              ↻
            </button>
          </div>
        </div>
        {logError && <div className="banner error">{logError}</div>}
        <pre className="log">{logText || "(keine Zeilen)"}</pre>
      </section>
    </div>
  );
}
