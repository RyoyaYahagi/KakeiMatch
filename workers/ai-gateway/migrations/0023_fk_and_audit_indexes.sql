-- Child-side foreign-key indexes: deleting an expired native session (ON DELETE CASCADE) or a feedback row
-- (ON DELETE SET NULL) otherwise scans the whole child table once per parent row.
CREATE INDEX IF NOT EXISTS native_ai_tokens_session_hash_idx ON native_ai_tokens(session_hash);
CREATE INDEX IF NOT EXISTS native_challenges_session_hash_idx ON native_challenges(session_hash);
CREATE INDEX IF NOT EXISTS contact_submissions_feedback_id_idx ON contact_submissions(feedback_id);

-- The admin audit log is read newest-first; the existing index leads with target columns. Ascending is enough
-- because SQLite scans it backwards, and it keeps the tie order of ascending reads unchanged.
CREATE INDEX IF NOT EXISTS admin_audit_log_created_idx ON admin_audit_log(created_at);
