-- Comments on a photo or video: short notes from the people who can sign in. Private like everything else.
-- Items are never deleted (archive-only), so a comment always has its item. A comment can be removed by its author.
CREATE TABLE comments (
  id          TEXT PRIMARY KEY,
  item_id     TEXT NOT NULL REFERENCES items (id) ON DELETE CASCADE,
  body        TEXT NOT NULL CHECK (length(body) BETWEEN 1 AND 2000),
  author      TEXT NOT NULL,
  created_at  TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
);
CREATE INDEX comments_item ON comments (item_id, created_at);
