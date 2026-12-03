-- PROTOTYPE, wipe me. Scratch schema for the sandbox-identity prototypes.
--
-- Every sandbox gets its own Postgres login role, named sbx_<sandbox-id> and
-- created by the data API on the sandbox's first request. Agent SQL runs as
-- that role, which is a member of no other role, so it cannot SET ROLE to
-- another sandbox. Postgres fills in who wrote each row from current_user.

-- One row per sandbox role. Written only by the data API's admin connection.
CREATE TABLE sandboxes (
    db_role    text PRIMARY KEY,
    sandbox_id text NOT NULL UNIQUE,
    identity   text NOT NULL,  -- the SPIFFE ID, or 'middleware'
    first_seen timestamptz NOT NULL DEFAULT now(),
    last_seen  timestamptz NOT NULL DEFAULT now()
);

-- Display names, written only by the admin connection: registered by the host
-- (a SPIFFE ID carries no name) or taken from the middleware's signed headers.
CREATE TABLE sandbox_names (
    sandbox_id text PRIMARY KEY,
    name       text NOT NULL
);

-- Private notes: each sandbox sees and writes only its own.
CREATE TABLE notes (
    id         bigserial PRIMARY KEY,
    db_role    text        NOT NULL DEFAULT current_user,
    sandbox_id text        NOT NULL DEFAULT substr(current_user, 5),
    body       text        NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE notes ENABLE ROW LEVEL SECURITY;
ALTER TABLE notes FORCE ROW LEVEL SECURITY;

CREATE POLICY own_rows ON notes
    USING (db_role = current_user)
    WITH CHECK (db_role = current_user AND sandbox_id = substr(current_user, 5));

-- Team messages: every sandbox reads all of them, but the author comes from
-- the connected role, so no sandbox can post as another.
CREATE TABLE messages (
    id          bigserial PRIMARY KEY,
    at          timestamptz NOT NULL DEFAULT now(),
    author_role text        NOT NULL DEFAULT current_user,
    author_id   text        NOT NULL DEFAULT substr(current_user, 5),
    topic       text        NOT NULL,
    body        text        NOT NULL
);

ALTER TABLE messages ENABLE ROW LEVEL SECURITY;
ALTER TABLE messages FORCE ROW LEVEL SECURITY;

CREATE POLICY team_reads ON messages FOR SELECT USING (true);
CREATE POLICY own_posts ON messages FOR INSERT
    WITH CHECK (author_role = current_user AND author_id = substr(current_user, 5));

-- The data API grants each role SELECT, INSERT, DELETE on notes and SELECT,
-- INSERT on messages, directly: a shared group role would be one more role a
-- sandbox could SET ROLE to. No role may UPDATE or DELETE messages.
