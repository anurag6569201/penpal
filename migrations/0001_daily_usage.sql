CREATE TABLE IF NOT EXISTS penpal_daily_usage (
    principal TEXT NOT NULL,
    day TEXT NOT NULL,
    requests_used INTEGER NOT NULL DEFAULT 0,
    studio_used INTEGER NOT NULL DEFAULT 0,
    repair_used INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (principal, day)
);

CREATE INDEX IF NOT EXISTS penpal_daily_usage_day
    ON penpal_daily_usage (day);

CREATE TABLE IF NOT EXISTS penpal_pro_status (
    principal TEXT NOT NULL,
    original_transaction_id TEXT NOT NULL,
    valid_until_ms INTEGER NOT NULL,
    PRIMARY KEY (principal, original_transaction_id)
);
