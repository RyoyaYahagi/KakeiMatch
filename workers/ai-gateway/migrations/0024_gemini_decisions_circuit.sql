-- Receipt extraction (Interactions) and classification (Decisions) are separate Gemini upstreams. They shared one
-- circuit, so five failed classifications paused receipt reading for every user until an operator resumed it.
CREATE TABLE ai_provider_circuits_next (
  provider TEXT PRIMARY KEY CHECK (provider IN ('gemini', 'gemini:decisions', 'jev', 'jev:opencode', 'jev:openrouter')),
  opened_at INTEGER,
  reason TEXT CHECK (reason IN ('provider_failures', 'unknown_metering')),
  resumed_at INTEGER NOT NULL DEFAULT 0,
  resumed_after_event INTEGER NOT NULL DEFAULT 0
);
INSERT INTO ai_provider_circuits_next(provider, opened_at, reason, resumed_at, resumed_after_event)
  SELECT provider, opened_at, reason, resumed_at, resumed_after_event FROM ai_provider_circuits;
-- An open Gemini pause was caused by either upstream, so it is kept for both until the operator resumes each.
INSERT INTO ai_provider_circuits_next(provider, opened_at, reason, resumed_at, resumed_after_event)
  SELECT 'gemini:decisions', opened_at, reason, resumed_at, resumed_after_event
  FROM ai_provider_circuits WHERE provider='gemini' AND opened_at IS NOT NULL;
DROP TABLE ai_provider_circuits;
ALTER TABLE ai_provider_circuits_next RENAME TO ai_provider_circuits;
