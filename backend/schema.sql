-- greenlamp-publisher schema

CREATE TABLE IF NOT EXISTS clients (
    id          UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    name        TEXT NOT NULL,
    created_at  TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS articles (
    id                  UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    client_id           UUID NOT NULL REFERENCES clients(id) ON DELETE CASCADE,
    google_doc_url      TEXT,
    magazine            TEXT,
    preferred_publisher TEXT,
    chosen_publisher    TEXT,
    price_presswhizz    NUMERIC(10, 2),   -- USD
    price_linksme       NUMERIC(10, 2),   -- EUR
    price_prnews        NUMERIC(10, 2),   -- USD
    price_collaborator  NUMERIC(10, 2),   -- EUR
    status              TEXT NOT NULL DEFAULT 'submitted'
                            CHECK (status IN ('draft', 'submitted', 'approved', 'sent_to_publisher', 'published', 'not_published')),
    publisher_notes     TEXT,
    return_reason       TEXT,
    created_at          TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at          TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- Auto-update updated_at on every row change
CREATE OR REPLACE FUNCTION set_updated_at()
RETURNS TRIGGER AS $$
BEGIN
    NEW.updated_at = NOW();
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS articles_set_updated_at ON articles;
CREATE TRIGGER articles_set_updated_at
    BEFORE UPDATE ON articles
    FOR EACH ROW EXECUTE FUNCTION set_updated_at();

CREATE TABLE IF NOT EXISTS notifications (
    id          UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    user_role   TEXT NOT NULL CHECK (user_role IN ('denise', 'or', 'publisher')),
    article_id  UUID NOT NULL REFERENCES articles(id) ON DELETE CASCADE,
    message     TEXT NOT NULL,
    is_read     BOOLEAN NOT NULL DEFAULT FALSE,
    created_at  TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS profiles (
    id         UUID PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
    email      TEXT NOT NULL,
    role       TEXT NOT NULL CHECK (role IN ('denise', 'or', 'publisher')),
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- RLS: authenticated users can only read their own profile
ALTER TABLE profiles ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "profiles_select_own" ON profiles;
CREATE POLICY "profiles_select_own" ON profiles
    FOR SELECT USING (auth.uid() = id);

-- Indexes
CREATE INDEX IF NOT EXISTS articles_client_id_idx        ON articles(client_id);
CREATE INDEX IF NOT EXISTS articles_status_idx           ON articles(status);
CREATE INDEX IF NOT EXISTS notifications_user_role_idx   ON notifications(user_role);
CREATE INDEX IF NOT EXISTS notifications_article_id_idx  ON notifications(article_id);
CREATE INDEX IF NOT EXISTS notifications_is_read_idx     ON notifications(is_read);
CREATE INDEX IF NOT EXISTS profiles_role_idx             ON profiles(role);

-- ── Migration: add publisher_notes and return_reason columns ─────────────────
-- Run these once against the live Supabase DB (safe to run multiple times):
ALTER TABLE articles ADD COLUMN IF NOT EXISTS publisher_notes TEXT;
ALTER TABLE articles ADD COLUMN IF NOT EXISTS return_reason   TEXT;

-- ── Migration: add published_url column ──────────────────────────────────────
ALTER TABLE articles ADD COLUMN IF NOT EXISTS published_url TEXT;

-- ── Migration: add google_doc_url to clients ─────────────────────────────────
ALTER TABLE clients ADD COLUMN IF NOT EXISTS google_doc_url TEXT;

-- ── Migration: add reminder_sent column ──────────────────────────────────────
ALTER TABLE articles ADD COLUMN IF NOT EXISTS reminder_sent BOOLEAN DEFAULT FALSE;

-- ── Migration: add published_at column ───────────────────────────────────────
ALTER TABLE articles ADD COLUMN IF NOT EXISTS published_at TIMESTAMPTZ;

-- ── Migration: add assigned_to column (for "Other" publisher flow) ────────────
ALTER TABLE articles ADD COLUMN IF NOT EXISTS assigned_to TEXT;
-- values: 'denise' | 'or' | null (presswhizz/linksme articles always null)

-- ── Migration: add custom_publisher_note column ──────────────────────────────
ALTER TABLE articles ADD COLUMN IF NOT EXISTS custom_publisher_note TEXT;
-- Free-text destination for "Other" publisher articles (e.g. "Outreach.io")

-- ── Migration: add price fetch tracking columns ──────────────────────────────
-- prices_checked_at is set once the background price fetch completes, whether
-- or not it found a price. The frontend uses this to distinguish "still
-- fetching" (show spinner) from "fetch finished, no price found" (show
-- "Price unavailable") instead of spinning forever.
ALTER TABLE articles ADD COLUMN IF NOT EXISTS prices_checked_at TIMESTAMPTZ;
ALTER TABLE articles ADD COLUMN IF NOT EXISTS price_fetch_error TEXT;

-- ── Price catalog: Links.me, PRNews and Collaborator prices ──────────────────
-- These three sources are no longer scraped. Each syncs from an uploaded
-- CSV/TSV (or a Google Sheet) of magazine + price, and a price lookup is a
-- table read. PressWhizz is absent on purpose: it has no catalog and is
-- still fetched live.
CREATE TABLE IF NOT EXISTS publisher_prices (
    id         UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    source     TEXT NOT NULL CHECK (source IN ('linksme', 'prnews', 'collaborator')),
    domain     TEXT NOT NULL,          -- normalized: lowercase, no scheme/www/trailing slash
    price      NUMERIC(10, 2) NOT NULL,
    currency   TEXT,                   -- USD for Links.me and PRNews, EUR for Collaborator
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    UNIQUE (source, domain)
);

CREATE INDEX IF NOT EXISTS publisher_prices_domain_idx ON publisher_prices (domain);

-- One row per source: where it was loaded from and how the last load went.
CREATE TABLE IF NOT EXISTS publisher_price_sheets (
    source         TEXT PRIMARY KEY CHECK (source IN ('linksme', 'prnews', 'collaborator')),
    sheet_url      TEXT,
    source_label   TEXT,               -- the uploaded file's name, or the sheet's URL
    last_synced_at TIMESTAMPTZ,
    row_count      INTEGER,
    last_error     TEXT,
    status         TEXT NOT NULL DEFAULT 'ok'
                       CHECK (status IN ('ok', 'syncing', 'error')),
    updated_at     TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- A bulk Price Check that runs in the background. The work outlives the
-- request that started it, so its progress and result live here.
CREATE TABLE IF NOT EXISTS price_check_runs (
    id          UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    urls        JSONB NOT NULL,
    total       INTEGER NOT NULL,
    completed   INTEGER NOT NULL DEFAULT 0,
    status      TEXT NOT NULL DEFAULT 'running'
                    CHECK (status IN ('running', 'done', 'error')),
    results     JSONB,
    sheet_url   TEXT,
    error       TEXT,
    created_at  TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    finished_at TIMESTAMPTZ
);

CREATE INDEX IF NOT EXISTS price_check_runs_created_idx
    ON price_check_runs (created_at DESC);

-- RLS: these three are reached only by the FastAPI backend, which uses the
-- service_role key and so bypasses RLS. The frontend, which holds the public
-- anon key, never queries them. With RLS on and NO policy the default is
-- deny, which is exactly what is wanted: anyone holding the anon key — it
-- ships inside the frontend bundle and is readable by any visitor — is shut
-- out of all of it, the 355,662-row price catalog included.
--
-- Deliberately not FORCE ROW LEVEL SECURITY, which would also apply to the
-- table owner and is not needed here.
ALTER TABLE publisher_prices       ENABLE ROW LEVEL SECURITY;
ALTER TABLE publisher_price_sheets ENABLE ROW LEVEL SECURITY;
ALTER TABLE price_check_runs       ENABLE ROW LEVEL SECURITY;
