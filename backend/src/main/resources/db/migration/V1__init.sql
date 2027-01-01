-- Initial schema placeholder; real media tables go in V2+.
CREATE TABLE app_info (
    id         SERIAL PRIMARY KEY,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
