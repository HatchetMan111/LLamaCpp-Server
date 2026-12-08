import React, { useCallback, useEffect, useRef, useState } from "react";
import { api } from "./api.js";
import ChatView from "./views/ChatView.jsx";
import ModelsView from "./views/ModelsView.jsx";
import SystemView from "./views/SystemView.jsx";
import ApiView from "./views/ApiView.jsx";

const TABS = [
  { id: "chat", label: "💬 Chat" },
  { id: "models", label: "📦 Modelle" },
  { id: "system", label: "📊 System" },
  { id: "api", label: "🔌 API" },
];

export default function App() {
  const [view, setView] = useState("chat");
  const [status, setStatus] = useState(null);
  const [uiError, setUiError] = useState(null);
  const loadStatus = useCallback(async () => {
    try {
      const data = await api("GET", "/api/status");
      setStatus(data);
      setUiError(null);
    } catch (err) {
      setUiError(String(err.message || err));
    }
  }, []);

  useEffect(() => {
    loadStatus();
    const timer = setInterval(loadStatus, 5000);
    return () => clearInterval(timer);
  }, [loadStatus]);

  const llamaOk = status?.llama?.healthy;
  const activeName = status?.active_model?.name || "kein Modell";

  return (
    <div className="app">
      <header className="topbar">
        <div className="brand">
          <span className="logo">🦙</span>
          <div>
            <h1>llama.cpp</h1>
            <p className="sub">lokal im LXC · keine Cloud</p>
          </div>
        </div>
        <div className="pills">
          <span className={`pill ${llamaOk ? "ok" : "down"}`} title={status?.llama?.base || ""}>
            <span className="dot" /> {llamaOk ? "Inference läuft" : "Inference aus"}
          </span>
          <span className="pill neutral" title="Aktives Modell">
            🧠 {activeName}
          </span>
          {status?.llama?.version?.version && (
            <span className="pill neutral" title="llama.cpp-Version">
              {status.llama.version.version}
            </span>
          )}
        </div>
      </header>

      <nav className="tabs">
        {TABS.map((t) => (
          <button
            key={t.id}
            className={view === t.id ? "tab active" : "tab"}
            onClick={() => setView(t.id)}
          >
            {t.label}
          </button>
        ))}
      </nav>

      {uiError && (
        <div className="banner error">
          Manager nicht erreichbar: {uiError}
        </div>
      )}

      <main className="content">
        {view === "chat" && <ChatView status={status} onRefresh={loadStatus} />}
        {view === "models" && <ModelsView status={status} onRefresh={loadStatus} />}
        {view === "system" && <SystemView status={status} onRefresh={loadStatus} />}
        {view === "api" && <ApiView status={status} />}
      </main>

      <footer className="foot">
        <span>LlamaCpp-Proxmox · Manager {status?.manager_version || "…"}</span>
        <span>{status?.system?.hostname || ""}</span>
      </footer>
    </div>
  );
}
