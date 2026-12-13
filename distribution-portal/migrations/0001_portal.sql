CREATE TABLE devices (
  id TEXT PRIMARY KEY,
  udid_hash TEXT NOT NULL UNIQUE,
  udid_encrypted TEXT NOT NULL,
  name TEXT NOT NULL,
  model TEXT,
  os TEXT,
  platform TEXT NOT NULL CHECK (platform IN ('ios', 'ipados')),
  status TEXT NOT NULL DEFAULT 'Pending' CHECK (status IN ('Pending','Approved','Rejected','Revoked')),
  apple_registered INTEGER NOT NULL DEFAULT 0 CHECK (apple_registered IN (0,1)),
  profile_verified INTEGER NOT NULL CHECK (profile_verified IN (0,1)),
  created_at INTEGER NOT NULL,
  updated_at INTEGER NOT NULL
);

CREATE TABLE invitations (
  id TEXT PRIMARY KEY,
  code_hash TEXT NOT NULL UNIQUE,
  expires_at INTEGER NOT NULL,
  session_hash TEXT UNIQUE,
  session_expires_at INTEGER,
  device_id TEXT UNIQUE REFERENCES devices(id) ON DELETE CASCADE
);

CREATE TABLE profile_challenges (
  challenge_hash TEXT PRIMARY KEY,
  invitation_id TEXT NOT NULL UNIQUE REFERENCES invitations(id) ON DELETE CASCADE,
  expires_at INTEGER NOT NULL,
  result_encrypted TEXT,
  result_udid_hash TEXT
);

CREATE TABLE releases (
  id TEXT PRIMARY KEY,
  name TEXT NOT NULL,
  bundle_id TEXT NOT NULL,
  version TEXT NOT NULL,
  build TEXT NOT NULL,
  minimum_os TEXT NOT NULL,
  team_id TEXT NOT NULL,
  app_identifier TEXT NOT NULL,
  expires_at INTEGER NOT NULL,
  sha256 TEXT NOT NULL UNIQUE,
  size INTEGER NOT NULL CHECK (size > 0),
  object_key TEXT NOT NULL UNIQUE,
  object_etag TEXT NOT NULL,
  notes TEXT NOT NULL,
  icon_data TEXT,
  created_at INTEGER NOT NULL,
  published_at INTEGER,
  deleted_at INTEGER,
  UNIQUE (bundle_id, version, build)
);

CREATE TABLE release_devices (
  release_id TEXT NOT NULL REFERENCES releases(id) ON DELETE CASCADE,
  udid_hash TEXT NOT NULL,
  PRIMARY KEY (release_id, udid_hash)
);

CREATE TABLE portal_settings (
  singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
  current_release_id TEXT REFERENCES releases(id) ON DELETE SET NULL
);
INSERT INTO portal_settings (singleton) VALUES (1);

CREATE TABLE ota_grants (
  token_hash TEXT PRIMARY KEY,
  invitation_id TEXT NOT NULL REFERENCES invitations(id) ON DELETE CASCADE,
  release_id TEXT NOT NULL REFERENCES releases(id) ON DELETE CASCADE,
  expires_at INTEGER NOT NULL
);

CREATE TABLE rate_limits (
  key TEXT PRIMARY KEY,
  hits INTEGER NOT NULL,
  expires_at INTEGER NOT NULL
);

CREATE INDEX devices_created ON devices(created_at DESC);
CREATE INDEX challenges_expiration ON profile_challenges(expires_at);
CREATE INDEX invitations_expiration ON invitations(expires_at);
CREATE INDEX ota_grants_expiration ON ota_grants(expires_at);
CREATE INDEX rate_limits_expiration ON rate_limits(expires_at);
