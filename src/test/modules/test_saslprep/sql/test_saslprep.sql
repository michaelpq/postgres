-- Tests for SASLprep

CREATE EXTENSION test_saslprep;

-- Incomplete UTF-8 sequence.
SELECT test_saslprep('\xef');

-- Range of ASCII characters.
SELECT
    CASE
      WHEN a = 0   THEN '<NUL>'
      WHEN a < 32  THEN '<CTL_' || a::text || '>'
      WHEN a = 127 THEN '<DEL>'
      ELSE chr(a) END AS dat,
    set_byte('\x00'::bytea, 0, a) AS byt,
    test_saslprep(set_byte('\x00'::bytea, 0, a)) AS saslprep
  FROM generate_series(0,127) AS a;

-- Prohibited characters and bidirectional strings, checked after the
-- normalization.
-- U+0061 U+0340, normalized to U+00E0, allowed.
SELECT test_saslprep('\x61cd80');
-- U+FB1D, normalized to U+05D9 U+05B4, prohibited as a right-to-left string
-- has to end with a right-to-left character.
SELECT test_saslprep('\xefac9d');
-- Code points unassigned in Unicode 3.2, checked before the normalization.
-- U+03F9, which newer Unicode versions normalize to U+03A3.
SELECT test_saslprep('\xcfb9');
-- U+1D2C, which newer Unicode versions normalize to U+0041.
SELECT test_saslprep('\xe1b4ac');

DROP EXTENSION test_saslprep;
