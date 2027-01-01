-- =====================================================================
-- V2: Core schema foundation
--
-- Design: a WORK is the thing itself (a novel, a manga series, an anime,
-- a movie). An EDITION is one version of a work you can own or consume
-- (hardcover, ebook, audiobook, Blu-ray...). Authors, characters, genres
-- and (later) tracking attach to the work; ISBNs, page counts and files
-- attach to editions. Type-like columns use TEXT + CHECK instead of Postgres ENUMs
-- =====================================================================

-- Placeholder table from V1 is no longer needed
DROP TABLE app_info;

-- Keeps updated_at current on every UPDATE
CREATE FUNCTION set_updated_at() RETURNS trigger AS $$
BEGIN
    NEW.updated_at = now();
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

-- ---------------------------------------------------------------------
-- Images: one row per stored file under MEDIA_STORAGE_PATH.
-- Other tables reference images by id instead of storing paths directly.
-- ---------------------------------------------------------------------
CREATE TABLE image (
    id            BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    kind          TEXT NOT NULL CHECK (kind IN
                    ('cover', 'banner', 'backdrop', 'person', 'character', 'avatar',
                     'still', 'screenshot', 'logo')),
    storage_path  TEXT NOT NULL UNIQUE,     -- relative to the storage root, e.g. images/covers/ab/ab3f....webp
    content_hash  TEXT NOT NULL,            -- sha-256 of the file, for de-duplication
    mime_type     TEXT NOT NULL,
    width         INTEGER,
    height        INTEGER,
    source        TEXT NOT NULL CHECK (source IN ('upload', 'scan', 'provider')),
    source_provider TEXT,                   -- e.g. 'anilist' when source = 'provider'
    source_url    TEXT,                     -- original URL, for credit and refreshing
    created_at    TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX image_content_hash_idx ON image (content_hash);

-- ---------------------------------------------------------------------
-- Franchise: loose grouping of everything from the same story across
-- media, e.g. the manga, anime and light novel of one title. No ordering;
-- how works connect to each other is in work_relation.
-- ---------------------------------------------------------------------
CREATE TABLE franchise (
    id           BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    title        TEXT NOT NULL,
    sort_title   TEXT,
    description  TEXT,
    cover_image_id     BIGINT REFERENCES image (id) ON DELETE SET NULL,
    banner_image_id    BIGINT REFERENCES image (id) ON DELETE SET NULL,  -- wide header strip
    backdrop_image_id  BIGINT REFERENCES image (id) ON DELETE SET NULL,  -- full-page background
    logo_image_id      BIGINT REFERENCES image (id) ON DELETE SET NULL,  -- title logo (transparent)
    created_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at   TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE TRIGGER franchise_updated_at BEFORE UPDATE ON franchise
    FOR EACH ROW EXECUTE FUNCTION set_updated_at();

-- ---------------------------------------------------------------------
-- Content ratings: how mature a work is. Used for filtering, with each
-- user's maximum allowed level (later). "level" orders them: a user
-- allowed level 2 sees ratings 0-2. Specifics go in content_warning tags.
-- ---------------------------------------------------------------------
CREATE TABLE content_rating (
    id           BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    slug         TEXT NOT NULL UNIQUE CHECK (slug ~ '^[a-z0-9]+(-[a-z0-9]+)*$'),
    name         TEXT NOT NULL UNIQUE,
    level        SMALLINT NOT NULL UNIQUE CHECK (level >= 0),
    description  TEXT NOT NULL
);

INSERT INTO content_rating (slug, name, level, description) VALUES
    ('all-ages', 'All Ages', 0, 'Suitable for everyone.'),
    ('teen',     'Teen',     1, 'Some violence, language or suggestive themes.'),
    ('mature',   'Mature',   2, 'Strong violence, gore, or non-explicit sexual content.'),
    ('adult',    'Adult',    3, 'Explicit sexual content. 18+ only.');

-- ---------------------------------------------------------------------
-- Works: shared fields for every media type
-- ---------------------------------------------------------------------
CREATE TABLE work (
    id               BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    media_type       TEXT NOT NULL CHECK (media_type IN
                       ('book', 'manga', 'light_novel', 'anime', 'movie', 'tv', 'game')),
    title            TEXT NOT NULL,
    sort_title       TEXT,                  -- e.g. "Hobbit, The"
    description      TEXT,
    release_date     DATE,
    end_date         DATE,                  -- last release, for series that run over time
    release_status   TEXT CHECK (release_status IN
                       ('announced', 'releasing', 'finished', 'hiatus', 'cancelled')),
    original_language TEXT,                 -- BCP 47 code, e.g. 'ja', 'en'
    country_of_origin TEXT CHECK (country_of_origin ~ '^[A-Z]{2}$'),  -- ISO 3166, e.g. 'JP', 'KR' (manhwa), 'CN' (manhua)
    classification   TEXT CHECK (classification IN ('fiction', 'non_fiction')),  -- NULL for e.g. games
    content_rating_id BIGINT REFERENCES content_rating (id),  -- NULL = not rated yet
    official_rating  TEXT,                  -- e.g. 'PG-13', 'ESRB M'; display only
    franchise_id     BIGINT REFERENCES franchise (id) ON DELETE SET NULL,
    franchise_position NUMERIC(8, 2),       -- optional display/reading order within the franchise
    cover_image_id   BIGINT REFERENCES image (id) ON DELETE SET NULL,
    banner_image_id  BIGINT REFERENCES image (id) ON DELETE SET NULL,
    backdrop_image_id BIGINT REFERENCES image (id) ON DELETE SET NULL,
    logo_image_id    BIGINT REFERENCES image (id) ON DELETE SET NULL,
    locked_fields    TEXT[] NOT NULL DEFAULT '{}',  -- fields the user edited; scans/imports skip them
    created_at       TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at       TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX work_media_type_idx ON work (media_type);
CREATE INDEX work_franchise_idx ON work (franchise_id, franchise_position);
CREATE INDEX work_title_search_idx ON work USING GIN (to_tsvector('simple', title));
CREATE TRIGGER work_updated_at BEFORE UPDATE ON work
    FOR EACH ROW EXECUTE FUNCTION set_updated_at();

-- Direct links between works, e.g. anime -> adaptation of -> manga.
-- Store one direction; the reverse is implied
-- (adaptation <-> source, sequel <-> prequel, parent <-> side_story/spin_off).
CREATE TABLE work_relation (
    work_id          BIGINT NOT NULL REFERENCES work (id) ON DELETE CASCADE,
    related_work_id  BIGINT NOT NULL REFERENCES work (id) ON DELETE CASCADE,
    relation         TEXT NOT NULL CHECK (relation IN
                       ('adaptation', 'sequel', 'side_story', 'spin_off', 'alternative', 'other')),
    PRIMARY KEY (work_id, related_work_id, relation),
    CHECK (work_id <> related_work_id)
);
CREATE INDEX work_relation_related_idx ON work_relation (related_work_id);

-- Alternate titles: native, romanized, English, other translations
CREATE TABLE work_title (
    id          BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    work_id     BIGINT NOT NULL REFERENCES work (id) ON DELETE CASCADE,
    title       TEXT NOT NULL,
    language    TEXT,
    title_type  TEXT NOT NULL CHECK (title_type IN ('native', 'romanized', 'translated', 'synonym')),
    UNIQUE (work_id, title, language)
);

-- ---------------------------------------------------------------------
-- Type-specific details (one row per work of that type, same id)
-- Books and light novels have no table yet: their specifics (ISBN, pages)
-- live on the edition.
-- ---------------------------------------------------------------------
CREATE TABLE manga_details (
    work_id            BIGINT PRIMARY KEY REFERENCES work (id) ON DELETE CASCADE,
    volume_count       INTEGER,
    chapter_count      INTEGER,
    reading_direction  TEXT NOT NULL DEFAULT 'rtl' CHECK (reading_direction IN ('rtl', 'ltr', 'vertical'))
);

CREATE TABLE anime_details (
    work_id           BIGINT PRIMARY KEY REFERENCES work (id) ON DELETE CASCADE,
    format            TEXT CHECK (format IN ('tv', 'movie', 'ova', 'ona', 'special')),
    episode_count     INTEGER,
    episode_minutes   INTEGER,
    season            TEXT CHECK (season IN ('winter', 'spring', 'summer', 'fall')),
    season_year       INTEGER
);

CREATE TABLE movie_details (
    work_id          BIGINT PRIMARY KEY REFERENCES work (id) ON DELETE CASCADE,
    runtime_minutes  INTEGER
);

CREATE TABLE tv_details (
    work_id        BIGINT PRIMARY KEY REFERENCES work (id) ON DELETE CASCADE,
    season_count   INTEGER,
    episode_count  INTEGER
);

CREATE TABLE game_details (
    work_id    BIGINT PRIMARY KEY REFERENCES work (id) ON DELETE CASCADE,
    platforms  TEXT[] NOT NULL DEFAULT '{}'   -- e.g. {'pc','switch'}
);

-- ---------------------------------------------------------------------
-- Parts: chapters, episodes and seasons inside a work
-- A season is a part; its episodes point to it with parent_id.
-- Episodes have enough detail for their own page (description, still,
-- screenshots, guest cast, characters).
-- ---------------------------------------------------------------------
CREATE TABLE work_part (
    id               BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    work_id          BIGINT NOT NULL REFERENCES work (id) ON DELETE CASCADE,
    parent_id        BIGINT REFERENCES work_part (id) ON DELETE CASCADE,
    kind             TEXT NOT NULL CHECK (kind IN ('volume', 'chapter', 'season', 'episode')),
    number           NUMERIC(8, 2),         -- allows chapter 10.5; season 0 = specials
    absolute_number  NUMERIC(8, 2),         -- anime: numbering across all seasons
    episode_type     TEXT CHECK (episode_type IN ('regular', 'special', 'recap', 'filler', 'ova')),
    title            TEXT,
    description      TEXT,
    release_date     DATE,                  -- air date for episodes
    runtime_minutes  INTEGER,
    still_image_id   BIGINT REFERENCES image (id) ON DELETE SET NULL,  -- main episode image
    locked_fields    TEXT[] NOT NULL DEFAULT '{}',  -- fields the user edited; scans/imports skip them
    created_at       TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at       TIMESTAMPTZ NOT NULL DEFAULT now(),
    UNIQUE NULLS NOT DISTINCT (work_id, parent_id, kind, number),
    CHECK (episode_type IS NULL OR kind = 'episode')
);
CREATE INDEX work_part_work_idx ON work_part (work_id, kind, number);
CREATE INDEX work_part_parent_idx ON work_part (parent_id);
CREATE TRIGGER work_part_updated_at BEFORE UPDATE ON work_part
    FOR EACH ROW EXECUTE FUNCTION set_updated_at();

-- Screenshots and other extra images for a part, in display order
CREATE TABLE work_part_image (
    part_id   BIGINT NOT NULL REFERENCES work_part (id) ON DELETE CASCADE,
    image_id  BIGINT NOT NULL REFERENCES image (id) ON DELETE CASCADE,
    position  INTEGER NOT NULL DEFAULT 0,
    caption   TEXT,
    PRIMARY KEY (part_id, image_id)
);

-- ---------------------------------------------------------------------
-- Editions: a version of a work you can own or consume
-- ---------------------------------------------------------------------
CREATE TABLE edition (
    id                BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    work_id           BIGINT NOT NULL REFERENCES work (id) ON DELETE CASCADE,
    format            TEXT NOT NULL CHECK (format IN
                        ('physical', 'ebook', 'audiobook', 'digital', 'disc', 'other')),
    title             TEXT,                 -- only if different from the work's title
    language          TEXT,
    publisher_id      BIGINT,               -- FK to company added below
    release_date      DATE,
    isbn_13           TEXT UNIQUE CHECK (isbn_13 ~ '^[0-9]{13}$'),
    isbn_10           TEXT UNIQUE CHECK (isbn_10 ~ '^[0-9]{9}[0-9X]$'),
    page_count        INTEGER,
    duration_seconds  INTEGER,              -- audiobooks
    narrator          TEXT,                 -- simple for now; could become a person link
    cover_image_id    BIGINT REFERENCES image (id) ON DELETE SET NULL,
    locked_fields    TEXT[] NOT NULL DEFAULT '{}',  -- fields the user edited; scans/imports skip them
    created_at        TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at        TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX edition_work_idx ON edition (work_id);
CREATE TRIGGER edition_updated_at BEFORE UPDATE ON edition
    FOR EACH ROW EXECUTE FUNCTION set_updated_at();

-- ---------------------------------------------------------------------
-- People (authors, artists, voice actors, directors...) and characters
-- ---------------------------------------------------------------------
CREATE TABLE person (
    id           BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    name         TEXT NOT NULL,
    sort_name    TEXT,                      -- e.g. "Tolkien, J. R. R."
    native_name  TEXT,
    biography    TEXT,
    birth_date   DATE,
    death_date   DATE,
    image_id     BIGINT REFERENCES image (id) ON DELETE SET NULL,
    created_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at   TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX person_name_idx ON person (name);

-- Pen names, alternate spellings, stage names
CREATE TABLE person_alias (
    person_id  BIGINT NOT NULL REFERENCES person (id) ON DELETE CASCADE,
    alias      TEXT NOT NULL,
    PRIMARY KEY (person_id, alias)
);
CREATE INDEX person_alias_alias_idx ON person_alias (alias);
CREATE TRIGGER person_updated_at BEFORE UPDATE ON person
    FOR EACH ROW EXECUTE FUNCTION set_updated_at();

CREATE TABLE work_person (
    work_id    BIGINT NOT NULL REFERENCES work (id) ON DELETE CASCADE,
    person_id  BIGINT NOT NULL REFERENCES person (id) ON DELETE CASCADE,
    role       TEXT NOT NULL CHECK (role IN
                 ('author', 'artist', 'illustrator', 'translator', 'director',
                  'writer', 'actor', 'voice_actor', 'composer', 'developer', 'other')),
    PRIMARY KEY (work_id, person_id, role)
);
CREATE INDEX work_person_person_idx ON work_person (person_id);

CREATE TABLE character (
    id           BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    name         TEXT NOT NULL,
    native_name  TEXT,
    description  TEXT,
    image_id     BIGINT REFERENCES image (id) ON DELETE SET NULL,
    created_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at   TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX character_name_idx ON character (name);

-- Other names a character is known by
CREATE TABLE character_alias (
    character_id  BIGINT NOT NULL REFERENCES character (id) ON DELETE CASCADE,
    alias         TEXT NOT NULL,
    PRIMARY KEY (character_id, alias)
);
CREATE INDEX character_alias_alias_idx ON character_alias (alias);
CREATE TRIGGER character_updated_at BEFORE UPDATE ON character
    FOR EACH ROW EXECUTE FUNCTION set_updated_at();

-- One character can appear in many works (the manga, the anime, the novel)
CREATE TABLE work_character (
    work_id       BIGINT NOT NULL REFERENCES work (id) ON DELETE CASCADE,
    character_id  BIGINT NOT NULL REFERENCES character (id) ON DELETE CASCADE,
    role          TEXT NOT NULL DEFAULT 'supporting' CHECK (role IN ('main', 'supporting', 'background')),
    PRIMARY KEY (work_id, character_id)
);
CREATE INDEX work_character_character_idx ON work_character (character_id);

-- Who voices a character in a work, per language (Japanese VA, English VA...)
CREATE TABLE work_character_voice (
    work_id       BIGINT NOT NULL,
    character_id  BIGINT NOT NULL,
    person_id     BIGINT NOT NULL REFERENCES person (id) ON DELETE CASCADE,
    language      TEXT NOT NULL,            -- BCP 47, e.g. 'ja', 'en'
    PRIMARY KEY (work_id, character_id, person_id, language),
    FOREIGN KEY (work_id, character_id)
        REFERENCES work_character (work_id, character_id) ON DELETE CASCADE
);
CREATE INDEX work_character_voice_person_idx ON work_character_voice (person_id);

-- Per-episode credits: guest stars, episode director/writer, etc.
CREATE TABLE work_part_person (
    part_id    BIGINT NOT NULL REFERENCES work_part (id) ON DELETE CASCADE,
    person_id  BIGINT NOT NULL REFERENCES person (id) ON DELETE CASCADE,
    role       TEXT NOT NULL CHECK (role IN
                 ('director', 'writer', 'actor', 'guest_star', 'voice_actor', 'other')),
    PRIMARY KEY (part_id, person_id, role)
);
CREATE INDEX work_part_person_person_idx ON work_part_person (person_id);

-- Characters who appear in a specific episode or chapter
CREATE TABLE work_part_character (
    part_id       BIGINT NOT NULL REFERENCES work_part (id) ON DELETE CASCADE,
    character_id  BIGINT NOT NULL REFERENCES character (id) ON DELETE CASCADE,
    PRIMARY KEY (part_id, character_id)
);
CREATE INDEX work_part_character_character_idx ON work_part_character (character_id);

-- ---------------------------------------------------------------------
-- Companies: studios, publishers, developers, networks, labels
-- ---------------------------------------------------------------------
CREATE TABLE company (
    id             BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    name           TEXT NOT NULL,
    native_name    TEXT,
    description    TEXT,
    country        TEXT CHECK (country ~ '^[A-Z]{2}$'),
    logo_image_id  BIGINT REFERENCES image (id) ON DELETE SET NULL,
    created_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at     TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX company_name_idx ON company (name);
CREATE TRIGGER company_updated_at BEFORE UPDATE ON company
    FOR EACH ROW EXECUTE FUNCTION set_updated_at();

CREATE TABLE work_company (
    work_id     BIGINT NOT NULL REFERENCES work (id) ON DELETE CASCADE,
    company_id  BIGINT NOT NULL REFERENCES company (id) ON DELETE CASCADE,
    role        TEXT NOT NULL CHECK (role IN
                  ('studio', 'publisher', 'developer', 'network', 'label', 'distributor', 'other')),
    PRIMARY KEY (work_id, company_id, role)
);
CREATE INDEX work_company_company_idx ON work_company (company_id);

-- Edition publisher (e.g. the English publisher of a translated manga)
ALTER TABLE edition ADD CONSTRAINT edition_publisher_fk
    FOREIGN KEY (publisher_id) REFERENCES company (id) ON DELETE SET NULL;

-- ---------------------------------------------------------------------
-- Genres: a short, curated list of what KIND of story a work is.
-- Seeded here; only admins or later migrations add new ones.
-- Any number of genres per work (enforced by the application).
-- Fiction / non-fiction is NOT a genre: see work.classification.
-- ---------------------------------------------------------------------
CREATE TABLE genre (
    id              BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    slug            TEXT NOT NULL UNIQUE CHECK (slug ~ '^[a-z0-9]+(-[a-z0-9]+)*$'),
    name            TEXT NOT NULL UNIQUE,
    description     TEXT NOT NULL,
    classification  TEXT CHECK (classification IN ('fiction', 'non_fiction')),  -- NULL = either
    media_types     TEXT[],                  -- NULL = all media types
    -- Works with this genre must have at least this rating (enforced by the application)
    min_content_rating_id BIGINT REFERENCES content_rating (id)
);

CREATE TABLE work_genre (
    work_id   BIGINT NOT NULL REFERENCES work (id) ON DELETE CASCADE,
    genre_id  BIGINT NOT NULL REFERENCES genre (id) ON DELETE CASCADE,
    PRIMARY KEY (work_id, genre_id)
);
CREATE INDEX work_genre_genre_idx ON work_genre (genre_id);

INSERT INTO genre (slug, name, classification, description) VALUES
    -- Fiction
    ('action',          'Action',          'fiction', 'Driven by physical conflict, fights, chases and set pieces.'),
    ('adventure',       'Adventure',       'fiction', 'Journeys, exploration and quests into the unknown.'),
    ('comedy',          'Comedy',          'fiction', 'Primarily intended to be funny.'),
    ('drama',           'Drama',           'fiction', 'Focused on emotional conflict and character development.'),
    ('fantasy',         'Fantasy',         'fiction', 'Set in worlds with magic or other impossible elements.'),
    ('horror',          'Horror',          'fiction', 'Intended to frighten, disturb or unsettle.'),
    ('mystery',         'Mystery',         'fiction', 'Centred on solving a puzzle, crime or hidden truth.'),
    ('psychological',   'Psychological',   'fiction', 'Focused on the mind, perception and mental states of characters.'),
    ('romance',         'Romance',         'fiction', 'Centred on a romantic relationship.'),
    ('science-fiction', 'Science Fiction', 'fiction', 'Built on imagined science or technology.'),
    ('slice-of-life',   'Slice of Life',   'fiction', 'Everyday life and ordinary experiences.'),
    ('sports',          'Sports',          'fiction', 'Centred on athletes, teams or competition.'),
    ('supernatural',    'Supernatural',    'fiction', 'Ghosts, spirits, curses or the paranormal in an otherwise real world.'),
    ('thriller',        'Thriller',        'fiction', 'Sustained suspense, danger and tension.'),
    ('musical',         'Musical',         'fiction', 'Music and performance are central to the story.'),
    -- Either
    ('historical',      'Historical',      NULL,      'Set in, or about, a real past period.'),
    -- Non-fiction
    ('biography',       'Biography',       'non_fiction', 'The life of a real person, written by someone else.'),
    ('memoir',          'Memoir',          'non_fiction', 'The author''s own life and experiences.'),
    ('history',         'History',         'non_fiction', 'Accounts and analysis of real past events.'),
    ('science',         'Science',         'non_fiction', 'Explains scientific topics and discoveries.'),
    ('self-help',       'Self-Help',       'non_fiction', 'Practical guidance for personal improvement.'),
    ('true-crime',      'True Crime',      'non_fiction', 'Real crimes and their investigation.'),
    ('documentary',     'Documentary',     'non_fiction', 'Factual film or TV about real subjects.'),
    -- Adult (sexual content is the point of the work, not just part of it)
    ('erotica',         'Erotica',         'fiction', 'Written works centred on explicit sexual content.'),
    ('hentai',          'Hentai',          'fiction', 'Anime, manga or games centred on explicit sexual content.');

UPDATE genre SET media_types = '{movie,tv,anime}' WHERE slug = 'documentary';
UPDATE genre SET media_types = '{book,light_novel}' WHERE slug = 'erotica';
UPDATE genre SET media_types = '{anime,manga,game}' WHERE slug = 'hentai';
UPDATE genre SET min_content_rating_id = (SELECT id FROM content_rating WHERE slug = 'adult')
    WHERE slug IN ('erotica', 'hentai');

-- ---------------------------------------------------------------------
-- Tags: open-ended descriptors, grouped by category
-- ---------------------------------------------------------------------
CREATE TABLE tag (
    id           BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    slug         TEXT NOT NULL UNIQUE CHECK (slug ~ '^[a-z0-9]+(-[a-z0-9]+)*$'),
    name         TEXT NOT NULL UNIQUE,
    category     TEXT NOT NULL CHECK (category IN
                   ('character', 'setting', 'theme', 'content_warning', 'other')),
    description  TEXT,
    created_at   TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX tag_category_idx ON tag (category);

CREATE TABLE work_tag (
    work_id     BIGINT NOT NULL REFERENCES work (id) ON DELETE CASCADE,
    tag_id      BIGINT NOT NULL REFERENCES tag (id) ON DELETE CASCADE,
    is_spoiler  BOOLEAN NOT NULL DEFAULT false,
    relevance   SMALLINT CHECK (relevance BETWEEN 0 AND 100),  -- how central the tag is
    PRIMARY KEY (work_id, tag_id)
);
CREATE INDEX work_tag_tag_idx ON work_tag (tag_id);

-- Tags on a single episode or chapter (e.g. a beach episode, a gory chapter)
CREATE TABLE work_part_tag (
    part_id     BIGINT NOT NULL REFERENCES work_part (id) ON DELETE CASCADE,
    tag_id      BIGINT NOT NULL REFERENCES tag (id) ON DELETE CASCADE,
    is_spoiler  BOOLEAN NOT NULL DEFAULT false,
    PRIMARY KEY (part_id, tag_id)
);
CREATE INDEX work_part_tag_tag_idx ON work_part_tag (tag_id);

-- ---------------------------------------------------------------------
-- External IDs: link a local work/part/person/character to a provider's ID.
-- Exactly one of the four target columns is set.
-- ---------------------------------------------------------------------
CREATE TABLE external_id (
    id            BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    provider      TEXT NOT NULL,            -- 'anilist', 'mangadex', 'openlibrary', 'tmdb', 'igdb'...
    external_key  TEXT NOT NULL,
    work_id       BIGINT REFERENCES work (id) ON DELETE CASCADE,
    work_part_id  BIGINT REFERENCES work_part (id) ON DELETE CASCADE,
    person_id     BIGINT REFERENCES person (id) ON DELETE CASCADE,
    character_id  BIGINT REFERENCES character (id) ON DELETE CASCADE,
    CHECK (num_nonnulls(work_id, work_part_id, person_id, character_id) = 1)
);
CREATE UNIQUE INDEX external_id_work_uq      ON external_id (provider, external_key) WHERE work_id IS NOT NULL;
CREATE UNIQUE INDEX external_id_part_uq      ON external_id (provider, external_key) WHERE work_part_id IS NOT NULL;
CREATE UNIQUE INDEX external_id_person_uq    ON external_id (provider, external_key) WHERE person_id IS NOT NULL;
CREATE UNIQUE INDEX external_id_character_uq ON external_id (provider, external_key) WHERE character_id IS NOT NULL;

-- ---------------------------------------------------------------------
-- Libraries: user folders the app scans (read-only) for files
-- ---------------------------------------------------------------------
CREATE TABLE library (
    id               BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    name             TEXT NOT NULL UNIQUE,
    default_type     TEXT NOT NULL CHECK (default_type IN ('book', 'manga', 'light_novel')),
    scan_interval_minutes INTEGER,          -- NULL = manual scans only
    last_scanned_at  TIMESTAMPTZ,
    created_at       TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at       TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE TRIGGER library_updated_at BEFORE UPDATE ON library
    FOR EACH ROW EXECUTE FUNCTION set_updated_at();

CREATE TABLE library_folder (
    id          BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    library_id  BIGINT NOT NULL REFERENCES library (id) ON DELETE CASCADE,
    path        TEXT NOT NULL UNIQUE        -- absolute path on the server
);

-- One row per file found on disk. Linked to an edition once matched.
CREATE TABLE library_file (
    id               BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    folder_id        BIGINT NOT NULL REFERENCES library_folder (id) ON DELETE CASCADE,
    relative_path    TEXT NOT NULL,         -- relative to the folder path
    format           TEXT NOT NULL CHECK (format IN ('epub', 'pdf', 'cbz', 'cbr', 'cb7', 'image_folder')),
    size_bytes       BIGINT NOT NULL,
    modified_at      TIMESTAMPTZ NOT NULL,  -- file's mtime, to skip unchanged files
    content_hash     TEXT,                  -- sha-256, to recognise moved/renamed files
    status           TEXT NOT NULL DEFAULT 'present' CHECK (status IN ('present', 'missing')),
    edition_id       BIGINT REFERENCES edition (id) ON DELETE SET NULL,
    work_part_id     BIGINT REFERENCES work_part (id) ON DELETE SET NULL,  -- the volume/chapter this file holds
    first_seen_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
    last_scanned_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
    UNIQUE (folder_id, relative_path)
);
CREATE INDEX library_file_hash_idx ON library_file (content_hash);
CREATE INDEX library_file_edition_idx ON library_file (edition_id);
CREATE INDEX library_file_part_idx ON library_file (work_part_id);

-- ---------------------------------------------------------------------
-- Custom fields: user-defined fields (e.g. a character's Age or
-- Affiliation) for characters, people, works, parts, companies and
-- franchises. Fields are defined once; values hang off each entity.
-- Only admins create fields for now; a per-user owner can come with users.
-- ---------------------------------------------------------------------
CREATE TABLE custom_field (
    id            BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    entity_type   TEXT NOT NULL CHECK (entity_type IN
                    ('character', 'person', 'work', 'work_part', 'company', 'franchise')),
    name          TEXT NOT NULL,            -- e.g. 'Age', 'Affiliation'
    description   TEXT,
    field_type    TEXT NOT NULL CHECK (field_type IN
                    ('text', 'long_text', 'number', 'date', 'boolean', 'url', 'select')),
    options       JSONB,                    -- allowed choices for 'select', e.g. ["Human","Elf"]
    allow_multiple BOOLEAN NOT NULL DEFAULT false,  -- value is a JSON array, e.g. several affiliations
    franchise_id  BIGINT REFERENCES franchise (id) ON DELETE CASCADE,  -- NULL = everywhere; else only this franchise
    position      INTEGER NOT NULL DEFAULT 0,       -- display order
    created_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
    UNIQUE NULLS NOT DISTINCT (entity_type, franchise_id, name),
    UNIQUE (id, entity_type),                -- target for the value table's composite FK
    CHECK ((field_type = 'select') = (options IS NOT NULL))
);
CREATE TRIGGER custom_field_updated_at BEFORE UPDATE ON custom_field
    FOR EACH ROW EXECUTE FUNCTION set_updated_at();

-- One value of a custom field for one entity. Exactly one entity column is
-- set, and it must match the field's entity_type.
-- context_work_id: optional override for a specific work, e.g. a character
-- is 17 by default but 20 in the sequel.
CREATE TABLE custom_field_value (
    id               BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    field_id         BIGINT NOT NULL,
    entity_type      TEXT NOT NULL,
    character_id     BIGINT REFERENCES character (id) ON DELETE CASCADE,
    person_id        BIGINT REFERENCES person (id) ON DELETE CASCADE,
    work_id          BIGINT REFERENCES work (id) ON DELETE CASCADE,
    work_part_id     BIGINT REFERENCES work_part (id) ON DELETE CASCADE,
    company_id       BIGINT REFERENCES company (id) ON DELETE CASCADE,
    franchise_id     BIGINT REFERENCES franchise (id) ON DELETE CASCADE,
    context_work_id  BIGINT REFERENCES work (id) ON DELETE CASCADE,
    value            JSONB NOT NULL,        -- "Survey Corps", 17, true, ["A","B"]...
    is_spoiler       BOOLEAN NOT NULL DEFAULT false,
    created_at       TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at       TIMESTAMPTZ NOT NULL DEFAULT now(),
    FOREIGN KEY (field_id, entity_type)
        REFERENCES custom_field (id, entity_type) ON DELETE CASCADE,
    CHECK (num_nonnulls(character_id, person_id, work_id, work_part_id, company_id, franchise_id) = 1),
    CHECK (CASE entity_type
             WHEN 'character' THEN character_id IS NOT NULL
             WHEN 'person'    THEN person_id    IS NOT NULL
             WHEN 'work'      THEN work_id      IS NOT NULL
             WHEN 'work_part' THEN work_part_id IS NOT NULL
             WHEN 'company'   THEN company_id   IS NOT NULL
             WHEN 'franchise' THEN franchise_id IS NOT NULL
           END),
    UNIQUE NULLS NOT DISTINCT (field_id, character_id, person_id, work_id,
                               work_part_id, company_id, franchise_id, context_work_id)
);
CREATE INDEX custom_field_value_character_idx ON custom_field_value (character_id) WHERE character_id IS NOT NULL;
CREATE INDEX custom_field_value_person_idx    ON custom_field_value (person_id)    WHERE person_id IS NOT NULL;
CREATE INDEX custom_field_value_work_idx      ON custom_field_value (work_id)      WHERE work_id IS NOT NULL;
CREATE INDEX custom_field_value_part_idx      ON custom_field_value (work_part_id) WHERE work_part_id IS NOT NULL;
CREATE INDEX custom_field_value_company_idx   ON custom_field_value (company_id)   WHERE company_id IS NOT NULL;
CREATE INDEX custom_field_value_franchise_idx ON custom_field_value (franchise_id) WHERE franchise_id IS NOT NULL;
CREATE TRIGGER custom_field_value_updated_at BEFORE UPDATE ON custom_field_value
    FOR EACH ROW EXECUTE FUNCTION set_updated_at();

-- ---------------------------------------------------------------------
-- Stable IDs for export/import. The BIGINT ids are for joins inside this
-- database; the uuid identifies a row across installs and exports forever.
-- ---------------------------------------------------------------------
ALTER TABLE franchise    ADD COLUMN uuid UUID NOT NULL UNIQUE DEFAULT gen_random_uuid();
ALTER TABLE work         ADD COLUMN uuid UUID NOT NULL UNIQUE DEFAULT gen_random_uuid();
ALTER TABLE work_part    ADD COLUMN uuid UUID NOT NULL UNIQUE DEFAULT gen_random_uuid();
ALTER TABLE edition      ADD COLUMN uuid UUID NOT NULL UNIQUE DEFAULT gen_random_uuid();
ALTER TABLE person       ADD COLUMN uuid UUID NOT NULL UNIQUE DEFAULT gen_random_uuid();
ALTER TABLE character    ADD COLUMN uuid UUID NOT NULL UNIQUE DEFAULT gen_random_uuid();
ALTER TABLE company      ADD COLUMN uuid UUID NOT NULL UNIQUE DEFAULT gen_random_uuid();
ALTER TABLE tag          ADD COLUMN uuid UUID NOT NULL UNIQUE DEFAULT gen_random_uuid();
ALTER TABLE custom_field ADD COLUMN uuid UUID NOT NULL UNIQUE DEFAULT gen_random_uuid();
ALTER TABLE image        ADD COLUMN uuid UUID NOT NULL UNIQUE DEFAULT gen_random_uuid();
