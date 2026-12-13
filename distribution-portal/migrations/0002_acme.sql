CREATE TABLE acme_registrations (
  id TEXT PRIMARY KEY,
  invitation_id TEXT NOT NULL UNIQUE REFERENCES invitations(id) ON DELETE CASCADE,
  expires_at INTEGER NOT NULL,
  client_identifier TEXT NOT NULL,
  challenge_token TEXT NOT NULL,
  state TEXT NOT NULL CHECK (state IN ('new', 'account', 'pending', 'ready', 'valid')),
  account_key TEXT,
  account_thumbprint TEXT,
  attestation_hash TEXT,
  attested_at INTEGER,
  attested_key TEXT,
  udid_encrypted TEXT,
  udid_hash TEXT,
  csr_hash TEXT,
  certificate TEXT
);

CREATE TABLE acme_nonces (
  registration_id TEXT NOT NULL REFERENCES acme_registrations(id) ON DELETE CASCADE,
  nonce TEXT NOT NULL,
  expires_at INTEGER NOT NULL,
  PRIMARY KEY (registration_id, nonce)
);

CREATE INDEX acme_registrations_expiration ON acme_registrations(expires_at);
