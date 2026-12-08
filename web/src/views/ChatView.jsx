import React, { useCallback, useEffect, useRef, useState } from "react";
import { api, copyText, md } from "../api.js";

const SUGGESTIONS = [
  "Erkläre mir in drei Sätzen, was ein GGUF-Modell ist.",
  "Schreibe ein Bash-Snippet, das die größten 5 Dateien im aktuellen Ordner zeigt.",
  "Was ist der Unterschied zwischen LXC und VM in Proxmox?",
];

export default function ChatView({ status, onRefresh }) {
  const [messages, setMessages] = useState([]);
  const [draft, setDraft] = useState("");
  const [streaming, setStreaming] = useState(false);
  const [error, setError] = useState(null);
  const [temperature, setTemperature] = useState(0.7);
  const [maxTokens, setMaxTokens] = useState(512);
  const [timings, setTimings] = useState(null);
  const abortRef = useRef(null);
  const listRef = useRef(null);
  const textareaRef = useRef(null);

  const healthy = status?.llama?.healthy;
  const modelReady = Boolean(status?.active_model?.exists);

  const scrollDown = useCallback(() => {
    const node = listRef.current;
    if (node) node.scrollTop = node.scrollHeight;
  }, []);

  useEffect(scrollDown, [messages, scrollDown]);

  const send = useCallback(
    async (textOverride) => {
      const text = (textOverride ?? draft).trim();
      if (!text || streaming) return;
      setDraft("");
      setError(null);
      const history = [...messages, { role: "user", content: text }];
      setMessages([...history, { role: "assistant", content: "" }]);
      setStreaming(true);
      const controller = new AbortController();
      abortRef.current = controller;
      let answer = "";
      let meta = null;
      try {
        const res = await fetch("/api/chat", {
          method: "POST",
          headers: { "content-type": "application/json" },
          body: JSON.stringify({
            messages: history.map(({ role, content }) => ({ role, content })),
            temperature,
            max_tokens: maxTokens,
          }),
          signal: controller.signal,
        });
        if (!res.ok || !res.body) {
          const detail = await res.text().catch(() => "");
          throw new Error(`HTTP ${res.status} ${detail.slice(0, 300)}`);
        }
        const reader = res.body.getReader();
        const decoder = new TextDecoder();
        let buffer = "";
        while (true) {
          const { value, done } = await reader.read();
          if (done) break;
          buffer += decoder.decode(value, { stream: true });
          const parts = buffer.split("\n\n");
          buffer = parts.pop() || "";
          for (const part of parts) {
            const line = part.split("\n").find((l) => l.startsWith("data:"));
            if (!line) continue;
            const payload = line.slice(5).trim();
            if (!payload || payload === "[DONE]") continue;
            let chunk;
            try {
              chunk = JSON.parse(payload);
            } catch {
              continue;
            }
            if (chunk.error) throw new Error(chunk.error);
            const delta = chunk.choices?.[0]?.delta?.content;
            if (delta) {
              answer += delta;
              setMessages((prev) => {
                const next = [...prev];
                next[next.length - 1] = { role: "assistant", content: answer };
                return next;
              });
            }
            if (chunk.timings) meta = chunk.timings;
          }
        }
        setTimings(meta);
        if (!answer) {
          setError("Keine Antwort erhalten – läuft llama-server? Siehe Tab „System“ → Logs.");
        }
      } catch (err) {
        if (err.name === "AbortError") {
          if (!answer) {
            setMessages((prev) => prev.slice(0, -1));
          }
        } else {
          setError(String(err.message || err));
        }
      } finally {
        setStreaming(false);
        abortRef.current = null;
        onRefresh?.();
      }
    },
    [draft, streaming, messages, temperature, maxTokens, onRefresh],
  );

  const stop = useCallback(() => {
    abortRef.current?.abort();
  }, []);

  const clear = useCallback(() => {
    setMessages([]);
    setTimings(null);
    setError(null);
  }, []);

  const onKeyDown = useCallback(
    (event) => {
      if (event.key === "Enter" && !event.shiftKey) {
        event.preventDefault();
        send();
      }
    },
    [send],
  );

  const exportChat = useCallback(async () => {
    const text = messages.map((m) => `${m.role === "user" ? "Du" : "Assistent"}: ${m.content}`).join("\n\n");
    await copyText(text);
  }, [messages]);

  return (
    <div className="chat-layout">
      <section className="chat-panel">
        <div className="chat-head">
          <div className="chat-head-info">
            <strong>{status?.active_model?.name || "kein Modell aktiv"}</strong>
            <span className="muted">
              {healthy ? "bereit" : "llama-server offline"} · Kontext {status?.llama?.n_ctx || status?.config?.ctx || "?"} Tokens
            </span>
          </div>
          <div className="chat-head-actions">
            <button className="btn ghost" onClick={exportChat} disabled={!messages.length} title="Verlauf kopieren">
              📋 Kopieren
            </button>
            <button className="btn ghost" onClick={clear} disabled={!messages.length || streaming}>
              🗑️ Leeren
            </button>
          </div>
        </div>

        {!modelReady && (
          <div className="banner warn">
            Kein Modell aktiv. Im Tab <strong>Modelle</strong> eines herunterladen und aktivieren.
          </div>
        )}
        {modelReady && !healthy && (
          <div className="banner warn">
            llama-server ist nicht gesund. Unter <strong>System</strong> neu starten und Logs prüfen.
          </div>
        )}

        <div className="messages" ref={listRef}>
          {messages.length === 0 && (
            <div className="empty">
              <p className="empty-title">🦙 Frag dein lokales Modell</p>
              <p className="muted">Alles bleibt im Container – keine Anfrage verlässt dein Netz.</p>
              <div className="suggestions">
                {SUGGESTIONS.map((s) => (
                  <button key={s} className="suggestion" onClick={() => send(s)} disabled={streaming || !healthy}>
                    {s}
                  </button>
                ))}
              </div>
            </div>
          )}
          {messages.map((message, index) => (
            <div key={index} className={`bubble ${message.role}`}>
              <div className="bubble-role">{message.role === "user" ? "Du" : "Assistent"}</div>
              {message.role === "assistant" ? (
                <div
                  className="bubble-body markdown"
                  dangerouslySetInnerHTML={{ __html: md(message.content || (streaming ? "…" : "")) }}
                />
              ) : (
                <div className="bubble-body">{message.content}</div>
              )}
            </div>
          ))}
        </div>

        {error && <div className="banner error">{error}</div>}

        {timings && (
          <div className="timings">
            Prompt: {timings.prompt_n} Tokens · {Math.round(timings.prompt_ms || 0)} ms · Generiert: {timings.predicted_n} Tokens ·{" "}
            {(timings.predicted_per_second || 0).toFixed(1)} Tokens/s
          </div>
        )}

        <div className="composer">
          <textarea
            ref={textareaRef}
            value={draft}
            placeholder={healthy ? "Nachricht schreiben … (Enter sendet, Shift+Enter = neue Zeile)" : "llama-server offline"}
            onChange={(event) => setDraft(event.target.value)}
            onKeyDown={onKeyDown}
            rows={3}
            disabled={streaming}
          />
          <div className="composer-side">
            {streaming ? (
              <button className="btn danger" onClick={stop}>
                ⏹ Stop
              </button>
            ) : (
              <button className="btn primary" onClick={() => send()} disabled={!draft.trim() || !healthy}>
                ➤ Senden
              </button>
            )}
            <label className="slider">
              <span>Temperatur {temperature.toFixed(1)}</span>
              <input
                type="range"
                min="0"
                max="1.5"
                step="0.1"
                value={temperature}
                onChange={(event) => setTemperature(Number(event.target.value))}
              />
            </label>
            <label className="slider">
              <span>Max. Tokens {maxTokens}</span>
              <input
                type="range"
                min="64"
                max="4096"
                step="64"
                value={maxTokens}
                onChange={(event) => setMaxTokens(Number(event.target.value))}
              />
            </label>
          </div>
        </div>
      </section>
    </div>
  );
}
