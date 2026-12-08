import React, { useCallback, useEffect, useState } from "react";
import { copyText } from "../api.js";

export default function ApiView({ status }) {
  const [origin, setOrigin] = useState("http://<CT-IP>:9931");
  const [copied, setCopied] = useState("");

  useEffect(() => {
    if (typeof window !== "undefined" && window.location?.origin) {
      setOrigin(window.location.origin);
    }
  }, []);

  const modelName = status?.active_model?.name || "Qwen3-1.7B-Q4_K_M";

  const snippets = [
    {
      id: "chat",
      title: "Chat (OpenAI-kompatibel)",
      code: `curl -s ${origin}/v1/chat/completions \\
  -H 'Content-Type: application/json' \\
  -d '{
    "model": "${modelName}",
    "messages": [{"role": "user", "content": "Hallo!"}]
  }'`,
    },
    {
      id: "stream",
      title: "Chat mit Streaming",
      code: `curl -N ${origin}/v1/chat/completions \\
  -H 'Content-Type: application/json' \\
  -d '{
    "model": "${modelName}",
    "messages": [{"role": "user", "content": "Zähle von 1 bis 10."}],
    "stream": true
  }'`,
    },
    {
      id: "health",
      title: "Health-Check",
      code: `curl -s ${origin}/health`,
    },
    {
      id: "python",
      title: "Python (openai-SDK)",
      code: `from openai import OpenAI

client = OpenAI(base_url="${origin}/v1", api_key="local")
answer = client.chat.completions.create(
    model="${modelName}",
    messages=[{"role": "user", "content": "Hallo!"}],
)
print(answer.choices[0].message.content)`,
    },
    {
      id: "javascript",
      title: "JavaScript (fetch)",
      code: `const res = await fetch("${origin}/v1/chat/completions", {
  method: "POST",
  headers: { "Content-Type": "application/json" },
  body: JSON.stringify({
    model: "${modelName}",
    messages: [{ role: "user", content: "Hallo!" }],
  }),
});
const data = await res.json();
console.log(data.choices[0].message.content);`,
    },
  ];

  const copy = useCallback(async (snippet) => {
    const ok = await copyText(snippet.code);
    setCopied(ok ? snippet.id : "");
    setTimeout(() => setCopied(""), 1600);
  }, []);

  return (
    <div className="stack">
      <section className="card">
        <div className="card-head">
          <h2>OpenAI-kompatible API</h2>
          <span className="badge ok">v1</span>
        </div>
        <p className="muted">
          Jede App, die die OpenAI-API spricht, kann hier andocken: <strong>Open WebUI</strong>,{" "}
          <strong>SillyTavern</strong>, <strong>Continue</strong>, <strong>LibreChat</strong> oder eigene Skripte.
          Als Base-URL <code>{origin}/v1</code> eintragen; ein API-Key wird nicht geprüft (nur lokales Netz!).
        </p>
        <dl className="kv">
          <dt>Base-URL</dt>
          <dd className="mono">{origin}/v1</dd>
          <dt>Modellname</dt>
          <dd className="mono">{modelName}</dd>
          <dt>API-Key</dt>
          <dd className="mono">beliebig (z. B. <code>local</code>)</dd>
        </dl>
      </section>

      {snippets.map((snippet) => (
        <section className="card" key={snippet.id}>
          <div className="card-head">
            <h2>{snippet.title}</h2>
            <button className="btn ghost" onClick={() => copy(snippet)}>
              {copied === snippet.id ? "✓ kopiert" : "📋 Kopieren"}
            </button>
          </div>
          <pre className="code">{snippet.code}</pre>
        </section>
      ))}

      <section className="card">
        <h2>Hinweise</h2>
        <ul className="list">
          <li>Der Manager proxied <code>/v1/*</code> an llama-server auf <code>127.0.0.1:18080</code> – nur dieser Port ist im LAN erreichbar.</li>
          <li>Der Kontext (Token-Fenster) steht in <code>/etc/llamacpp/llama-server.env</code> (<code>CTX</code>). Mehr Kontext = mehr RAM.</li>
          <li>Ein Modellwechsel lädt llama-server neu; laufende Anfragen brechen dabei ab.</li>
          <li>Ohne Authentifizierung: nur im vertrauenswürdigen LAN betreiben oder per Reverse-Proxy/SSO absichern.</li>
        </ul>
      </section>
    </div>
  );
}
