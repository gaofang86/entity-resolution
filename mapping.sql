-- Create canonical table from canonical file
CREATE TABLE canonical AS
SELECT *
FROM read_csv(
        '/Users/gaoyingzi/payerprice/Re_PayerPriceIntroductions/canonical.csv'
    );
--Check total canonical rows
SELECT COUNT(*) AS total_canonical
FROM canonical;
-- Add normalized canonical name column
ALTER TABLE canonical
ADD COLUMN canonical_norm VARCHAR;
-- Inspect canonical schema
DESCRIBE canonical;
-- Create match_names table from match file
CREATE TABLE match_names AS
SELECT column0 AS match_name
FROM read_csv(
        '/Users/gaoyingzi/payerprice/Re_PayerPriceIntroductions/match.csv',
        header = false
    );
-- Inspect match_names schema
DESCRIBE match_names;
-- Normalize canonical names, removing special characters and converting to lowercase
UPDATE canonical
SET canonical_norm = trim(
        regexp_replace(
            lower(PAYERS_INFO_PAYER_NAME),
            '[^a-z0-9]+',
            ' ',
            'g'
        )
    );
-- Create view to inspect normalized canonical names
CREATE OR REPLACE VIEW canonical_inspect AS
SELECT PAYERS_INFO_PAYER_NAME,
    canonical_norm
FROM canonical;
-- Normalize match names by converting to lowercase
ALTER TABLE match_names
ADD COLUMN match_norm VARCHAR;
UPDATE match_names
SET match_norm = lower(match_name);
-- Inspect tables and sample data
SHOW TABLES;
SELECT *
FROM canonical_inspect
LIMIT 10;
SELECT match_norm,
    COUNT(*) AS cnt
FROM match_names
GROUP BY match_norm
HAVING COUNT(*) > 1;
-- Create blocking key to reduce candidate pairs
CREATE OR REPLACE VIEW canonical_blocked AS
SELECT *,
    substr(canonical_norm, 1, 4) AS block_key
FROM canonical;
-- Create match_blocked view
CREATE OR REPLACE VIEW match_blocked AS
SELECT *,
    substr(match_norm, 1, 4) AS block_key
FROM match_names;
-- Remove spaces for distance-based matching
CREATE OR REPLACE VIEW canonical_cleaned AS
SELECT *,
    regexp_replace(canonical_norm, '\s+', '', 'g') AS canonical_nospace
FROM canonical;
-- Generate candidate pairs using block key
CREATE OR REPLACE VIEW candidate_pairs AS
SELECT *
FROM canonical_blocked c
    JOIN match_blocked m ON c.block_key = m.block_key;
-- Compute Levenshtein distance and identify exact matches
CREATE OR REPLACE VIEW candidate_with_lev AS
SELECT c.*,
    levenshtein(c.canonical_nospace, c.match_norm) AS lev_dist
FROM candidate_pairs c;
-- Compute Jaccard similarity for rejection filtering
CREATE OR REPLACE VIEW candidate_with_jaccard AS
SELECT *,
    jaccard(canonical_nospace, match_norm) AS jac_rej
FROM candidate_pairs;
SELECT DISTINCT min(jac_rej),
    avg(jac_rej),
    max(jac_rej),
    count(*)
FROM candidate_with_jaccard;
-- Extract exact matches with zero Levenshtein distance
CREATE OR REPLACE VIEW exact_matches AS
SELECT *
FROM candidate_with_lev
WHERE lev_dist = 0;
-- Reject Jaccard<0.3 matches unless match name>8 chars
CREATE OR REPLACE VIEW candidate_filter AS
SELECT *,
    CASE
        WHEN length(match_norm) < 8 THEN 'keep'
        WHEN jac_rej < 0.3 THEN 'reject'
        ELSE 'keep'
    END AS decision_flag
FROM candidate_with_jaccard;
-- Define abbreviation expansion rules
CREATE OR REPLACE VIEW abbreviation_rules AS
SELECT *
FROM (
        VALUES (
                'cdphp',
                'capital district physicians health plan'
            ),
            ('emi', 'emi health'),
            ('osu', 'ohio state university'),
            ('uha', 'university health alliance'),
            (
                'upmc',
                'university of pittsburgh medical center'
            ),
            ('mvp', 'mvp health care'),
            ('bcbs', 'blue cross blue shield')
    ) AS t(abbr, full_name_norm);
-- Abbreviation-based matching, canonical full name to match abbreviation
CREATE OR REPLACE VIEW abbrev_results AS
SELECT c.PAYERS_INFO_PAYER_NAME AS source,
    c.canonical_norm AS source_norm,
    r.full_name_norm AS full_name_norm,
    r.abbr AS canonical_abbr,
    m.match_name AS target,
    m.match_norm AS target_norm
FROM canonical c
    JOIN abbreviation_rules r ON c.canonical_norm LIKE '%' || r.full_name_norm || '%'
    JOIN match_names m ON m.match_norm = r.abbr;
-- Inspect length differences for abbreviation matches
SELECT c.canonical_norm,
    length(c.canonical_norm) AS len_c,
    r.full_name_norm,
    length(r.full_name_norm) AS len_r
FROM canonical c
    JOIN abbreviation_rules r ON c.canonical_norm LIKE '%blue cross%'
LIMIT 5;
-- Normalize whitespace before LIKE comparison to avoid false mismatches
SELECT regexp_replace(c.canonical_norm, '\s+', ' ', 'g') AS canon_clean,
    regexp_replace(r.full_name_norm, '\s+', ' ', 'g') AS rule_clean
FROM canonical c
    JOIN abbreviation_rules r ON regexp_replace(c.canonical_norm, '\s+', ' ', 'g') LIKE '%' || regexp_replace(r.full_name_norm, '\s+', ' ', 'g') || '%'
LIMIT 5;
-- Inspect abbreviation tokens for hidden characters or encoding issues 
SELECT abbr,
    length(abbr) AS len,
    hex(abbr) AS hex_repr
FROM abbreviation_rules;
-- Inspect match names containing abbreviation tokens
SELECT match_norm,
    length(match_norm) AS len,
    hex(match_norm) AS hex_repr
FROM match_names
WHERE match_norm LIKE '%bcbs%';
-- Apply abbreviation rules to canonical names
CREATE OR REPLACE VIEW canonical_abbr AS
SELECT c.*,
    CASE
        WHEN c.canonical_nospace LIKE '%' || replace(r.full_name_norm, ' ', '') || '%' THEN regexp_replace(
            c.canonical_nospace,
            replace(r.full_name_norm, ' ', ''),
            r.abbr,
            'g'
        )
        ELSE c.canonical_nospace
    END AS canonical_nospace_abbr
FROM canonical_cleaned c
    LEFT JOIN abbreviation_rules r ON c.canonical_nospace LIKE '%' || replace(r.full_name_norm, ' ', '') || '%';
-- Attach abbreviated canonical names to candidate pairs
CREATE OR REPLACE VIEW candidate_filter_abbr AS
SELECT cf.*,
    ca.canonical_nospace_abbr
FROM candidate_filter cf
    JOIN canonical_abbr ca ON cf.PAYERS_INFO_PAYER_NAME = ca.PAYERS_INFO_PAYER_NAME;
-- Strategy 1: Retain common suffixes during matching
-- Compute Levenshtein and Jaro-Winkler similarities on abbreviated names
CREATE OR REPLACE VIEW candidate_suffixlev AS
SELECT c.*,
    1.0 - levenshtein(
        c.canonical_nospace_abbr,
        c.match_norm
    )::DOUBLE / greatest(
        length(c.canonical_nospace_abbr),
        length(c.match_norm)
    ) AS lev_greater
FROM candidate_filter_abbr c;
-- Compute Jaro-Winkler similarity on abbreviated names
CREATE OR REPLACE VIEW candidate_suffixjaro AS
SELECT *,
    jaro_winkler_similarity(
        canonical_nospace_abbr,
        match_norm
    ) AS jaro_sim
FROM candidate_suffixlev;
-- Inspect similarity score distributions
SELECT floor(lev_greater * 10) / 10.0 AS lev_bucket,
    count(*) AS cnt
FROM candidate_suffixjaro
GROUP BY 1
ORDER BY 1;
SELECT floor(jaro_sim * 10) / 10.0 AS jaro_bucket,
    count(*) AS cnt
FROM candidate_suffixjaro
GROUP BY 1
ORDER BY 1;
-- Make matching decisions based on similarity thresholds
CREATE OR REPLACE VIEW candidate_suffixdec AS
SELECT *,
    CASE
        WHEN lev_greater >= 0.6
        AND jaro_sim > 0.8 THEN 'strong_match'
        WHEN lev_greater >= 0.5
        AND jaro_sim >= 0.7 THEN 'possible_match'
        ELSE 'reject'
    END AS decision
FROM candidate_suffixjaro;
-- Summarize decision outcomes
SELECT decision,
    count(*) AS cnt,
    round(count(*) * 100.0 / sum(count(*)) OVER (), 2) AS pct
FROM candidate_suffixdec
GROUP BY decision;
-- Strategy 2: Remove common suffixes before matching
CREATE OR REPLACE VIEW canonical_abbr_nosuffix AS
SELECT c.*,
    regexp_replace(
        c.canonical_nospace_abbr,
        '(nc|llc|co|companies|services|administration|benefit|program|contractedrate|negotiatedrate|allowable|replacement|options|plus|pro)',
        '',
        'g'
    ) AS canonical_nosuffix
FROM canonical_abbr c;
-- Attach no-suffix canonical names to candidate pairs
CREATE OR REPLACE VIEW candidate_nosuffix AS
SELECT cf.*,
    ca.canonical_nosuffix
FROM candidate_filter_abbr cf
    JOIN canonical_abbr_nosuffix ca ON cf.PAYERS_INFO_PAYER_NAME = ca.PAYERS_INFO_PAYER_NAME;
-- Compute Levenshtein similarity on no-suffix names
CREATE OR REPLACE VIEW candidate_nosuffixlev AS
SELECT c.*,
    1.0 - levenshtein(
        c.canonical_nosuffix,
        c.match_norm
    )::DOUBLE / greatest(
        length(c.canonical_nosuffix),
        length(c.match_norm)
    ) AS lev_greater
FROM candidate_nosuffix c;
-- Compute Jaro-Winkler similarity on no-suffix names
CREATE OR REPLACE VIEW candidate_nosuffixjaro AS
SELECT c.*,
    jaro_winkler_similarity(
        c.canonical_nosuffix,
        c.match_norm
    ) AS jaro_greater
FROM candidate_nosuffixlev c;
-- Inspect Levenshtein distributions for no-suffix strategy
SELECT floor(lev_greater * 10) / 10.0 AS lev_nosuffix,
    count(*) AS cnt
FROM candidate_nosuffixjaro
GROUP BY 1
ORDER BY 1;
--- Inspect Jaro similarity distribution for no-suffix strategy
SELECT floor(jaro_greater * 10) / 10.0 AS jaro_nosuffix,
    count(*) AS cnt
FROM candidate_nosuffixjaro
GROUP BY 1
ORDER BY 1;
-- Make matching decisions based on no-suffix similarities
CREATE OR REPLACE VIEW candidate_decision AS
SELECT *,
    CASE
        WHEN lev_greater >= 0.6
        AND jaro_greater > 0.8 THEN 'strong_match'
        WHEN lev_greater >= 0.4
        AND jaro_greater >= 0.6 THEN 'possible_match'
        ELSE 'reject'
    END AS decision
FROM candidate_nosuffixjaro;
-- Summarize decision outcomes for no-suffix strategy
SELECT decision,
    count(*) AS cnt,
    round(count(*) * 100.0 / sum(count(*)) OVER (), 2) AS pct
FROM candidate_decision
GROUP BY decision;
-- Compare decision distributions between two strategies
WITH counts AS (
    SELECT 'S1' AS strategy,
        decision,
        count(*) AS cnt
    FROM candidate_suffixdec
    GROUP BY 1,
        2
    UNION ALL
    SELECT 'S2' AS strategy,
        decision,
        count(*) AS cnt
    FROM candidate_decision
    GROUP BY 1,
        2
),
--total records per strategy for percentage
totals AS (
    SELECT strategy,
        sum(cnt) AS total_cnt
    FROM counts
    GROUP BY strategy
),
--attach percentage distribution to each decision
joined AS (
    SELECT c.strategy,
        c.decision,
        c.cnt,
        c.cnt * 1.0 / t.total_cnt AS pct
    FROM counts c
        JOIN totals t ON c.strategy = t.strategy
)
SELECT decision,
    --counts per strategy
    max(
        CASE
            WHEN strategy = 'S1' THEN cnt
        END
    ) AS cnt_s1,
    max(
        CASE
            WHEN strategy = 'S2' THEN cnt
        END
    ) AS cnt_s2,
    -- percentage change from S1 to S2
    round(
        max(
            CASE
                WHEN strategy = 'S2' THEN pct
            END
        ) - max(
            CASE
                WHEN strategy = 'S1' THEN pct
            END
        ),
        4
    ) AS delta_pct
FROM joined
GROUP BY decision
ORDER BY -- decision order for comparison
    CASE
        decision
        WHEN 'strong_match' THEN 1
        WHEN 'possible_match' THEN 2
        WHEN 'reject' THEN 3
        ELSE 4
    END;
-- Inspect possible matches unique to no-suffix strategy
SELECT canonical_nospace_abbr AS source_key,
    match_norm AS target_key,
    PAYERS_INFO_PAYER_NAME AS source_raw,
    match_name AS target_raw,
    decision,
    lev_greater,
    jaro_greater
FROM candidate_decision;
-- Find possible matches in no-suffix strategy not in suffix strategy
SELECT s2.canonical_nospace_abbr,
    s2.match_norm,
    s2.lev_greater,
    s2.jaro_greater
FROM candidate_decision AS s2
    LEFT JOIN candidate_suffixdec AS s1 ON s1.decision = 'possible_match'
    AND s1.canonical_nospace_abbr = s2.canonical_nospace_abbr
    AND s1.match_norm = s2.match_norm
WHERE s2.decision = 'possible_match'
    AND s1.canonical_nospace_abbr IS NULL
LIMIT 50;
-- Strategy 1 Revision: Require suffix containment for matches
CREATE OR REPLACE VIEW candidate_suffixreverse AS
SELECT c.*,
    CASE
        WHEN c.canonical_nospace_abbr LIKE c.match_norm || '%'
        OR c.canonical_nospace_abbr LIKE '%' || c.match_norm || '%' THEN 1
        ELSE 0
    END AS reverse_suffix
FROM candidate_suffixjaro c;
-- Summarize reverse binary suffix containment
CREATE OR REPLACE VIEW candidate_suffixrevised AS
SELECT c.*,
    CASE
        WHEN lev_greater >= 0.6
        AND jaro_sim > 0.8
        AND reverse_suffix = 1 THEN 'strong_match'
        WHEN lev_greater >= 0.5
        AND jaro_sim >= 0.7
        AND reverse_suffix = 1 THEN 'possible_match'
        ELSE 'reject'
    END AS decision
FROM candidate_suffixreverse c;
-- Summarize decision outcomes after revision
SELECT decision,
    count(*)
FROM candidate_suffixrevised
GROUP BY decision;
-- Strategy 2 Revision: Require suffix containment for no-suffix matches
CREATE OR REPLACE VIEW candidate_reverse AS
SELECT c.*,
    CASE
        WHEN canonical_nosuffix LIKE match_norm || '%'
        OR canonical_nosuffix LIKE '%' || match_norm || '%' THEN 1
        ELSE 0
    END AS reverse_nosuffix
FROM candidate_nosuffixjaro c;
-- Revise matching decisions based on binary containment
CREATE OR REPLACE VIEW candidate_revised AS
SELECT c.*,
    CASE
        WHEN lev_greater >= 0.6
        AND jaro_greater > 0.8
        AND reverse_nosuffix = 1 THEN 'strong_match'
        WHEN lev_greater >= 0.4
        AND jaro_greater >= 0.6
        AND reverse_nosuffix = 1 THEN 'possible_match'
        ELSE 'reject'
    END AS revisednosuffix
FROM candidate_reverse c;
-- Summarize reverse binary no-suffix containment
SELECT DISTINCT revisednosuffix,
    count(*)
FROM candidate_revised
GROUP BY revisednosuffix;
-- Further refine containment scoring for Strategy 1
CREATE OR REPLACE VIEW candidate_suffixrev AS
SELECT c.*,
    LENGTH(c.match_norm)::DOUBLE / NULLIF(LENGTH(c.canonical_nospace_abbr), 0) AS coverage_ratio,
    LENGTH(c.canonical_nospace_abbr)::DOUBLE / NULLIF(LENGTH(c.match_norm), 0) AS expansion_ratio,
    CASE
        WHEN c.canonical_nospace_abbr = c.match_norm THEN 1.0
        WHEN c.canonical_nospace_abbr LIKE c.match_norm || '%' THEN LENGTH(c.match_norm)::DOUBLE / LENGTH(c.canonical_nospace_abbr)
        WHEN c.canonical_nospace_abbr LIKE '%' || c.match_norm || '%' THEN LENGTH(c.match_norm)::DOUBLE / LENGTH(c.canonical_nospace_abbr) * 0.9
        ELSE 0.0
    END AS reversed_score
FROM candidate_suffixjaro c;
--Convert binary containment to refined score
--- Summarize refined containment scores
SELECT ROUND(reversed_score, 1) AS bucket,
    COUNT(*) AS cnt
FROM candidate_suffixrev
GROUP BY 1
ORDER BY 1;
-- Revise matching decisions based on refined containment scores
CREATE OR REPLACE VIEW candidate_suffixrevised AS
SELECT c.*,
    CASE
        WHEN lev_greater >= 0.6
        AND jaro_sim > 0.8
        AND reversed_score >= 0.7 THEN 'strong_match'
        WHEN lev_greater >= 0.5
        AND jaro_sim >= 0.7
        AND reversed_score >= 0.4 THEN 'possible_match'
        ELSE 'reject'
    END AS decision
FROM candidate_suffixrev c;
-- Summarize decision outcomes after refinement
SELECT DISTINCT decision,
    count(*)
FROM candidate_suffixrevised
GROUP BY decision;
CREATE OR REPLACE VIEW candidate_reverse AS
SELECT c.*,
    LENGTH(c.match_norm)::DOUBLE / NULLIF(LENGTH(c.canonical_nosuffix), 0) AS coverage_ratio,
    LENGTH(c.canonical_nospace_abbr)::DOUBLE / NULLIF(LENGTH(c.match_norm), 0) AS expansion_ratio,
    CASE
        WHEN c.canonical_nospace_abbr = c.match_norm THEN 1.0
        WHEN c.canonical_nosuffix LIKE c.match_norm || '%' THEN LENGTH(c.match_norm)::DOUBLE / LENGTH(c.canonical_nosuffix)
        WHEN c.canonical_nosuffix LIKE '%' || c.match_norm || '%' THEN LENGTH(c.match_norm)::DOUBLE / LENGTH(c.canonical_nosuffix) * 0.9
        ELSE 0.0
    END AS reversed_nosuffixscore
FROM candidate_nosuffixjaro c;
-- Summarize refined containment scores for no-suffix strategy
SELECT reversed_nosuffixscore,
    count(*)
FROM candidate_reverse
GROUP BY reversed_nosuffixscore;
-- Revise matching decisions based on refined containment scores for no-suffix strategy
SELECT ROUND(reversed_nosuffixscore, 1) AS reversednosuffixscore,
    COUNT(*) AS cnt
FROM candidate_reverse
GROUP BY 1
ORDER BY 1;
-- Revise matching decisions based on refined containment scores for no-suffix strategy
CREATE OR REPLACE VIEW candidate_revised AS
SELECT c.*,
    CASE
        WHEN lev_greater >= 0.6
        AND jaro_greater > 0.8
        AND reversed_nosuffixscore >= 0.7 THEN 'strong_match'
        WHEN lev_greater >= 0.4
        AND jaro_greater >= 0.6
        AND reversed_nosuffixscore >= 0.4 THEN 'possible_match'
        ELSE 'reject'
    END AS revisednosuffix
FROM candidate_reverse c;
-- Summarize decision outcomes after refinement for no-suffix strategy
WITH counts AS (
    SELECT 'S1' AS strategy,
        decision,
        count(*) AS cnt
    FROM candidate_suffixrevised
    GROUP BY 1,
        2
    UNION ALL
    SELECT 'S2' AS strategy,
        revisednosuffix AS category,
        count(*) AS cnt
    FROM candidate_revised
    GROUP BY 1,
        2
),
totals AS (
    SELECT strategy,
        sum(cnt) AS total_cnt
    FROM counts
    GROUP BY strategy
),
joined AS (
    SELECT c.strategy,
        c.decision,
        c.cnt,
        c.cnt * 1.0 / t.total_cnt AS pct
    FROM counts c
        JOIN totals t ON c.strategy = t.strategy
)
SELECT decision AS reviseddecision,
    max(
        CASE
            WHEN strategy = 'S1' THEN cnt
        END
    ) AS cnt_s1,
    max(
        CASE
            WHEN strategy = 'S2' THEN cnt
        END
    ) AS cnt_s2,
    round(
        max(
            CASE
                WHEN strategy = 'S2' THEN pct
            END
        ) - max(
            CASE
                WHEN strategy = 'S1' THEN pct
            END
        ),
        4
    ) AS delta_pct
FROM joined
GROUP BY decision
ORDER BY CASE
        decision
        WHEN 'strong_match' THEN 1
        WHEN 'possible_match' THEN 2
        WHEN 'reject' THEN 3
        ELSE 4
    END;
-- Summarize decision outcomes after refinement for no-suffix strategy
SELECT revisednosuffix,
    count(*)
FROM candidate_revised
GROUP BY revisednosuffix;
SELECT canonical_nospace_abbr,
    match_norm,
    lev_greater,
    jaro_greater,
    reversed_nosuffixscore
FROM candidate_revised
WHERE revisednosuffix = 'possible_match'
ORDER BY random()
LIMIT 100;
-- Create payer_entity view to assign entity IDs
CREATE OR REPLACE VIEW payer_entity AS
SELECT canonical_nospace_abbr AS source_key,
    match_norm AS entity_key,
    CASE
        WHEN revisednosuffix IN ('strong_match', 'possible_match') THEN md5(match_norm)
        ELSE NULL
    END AS payer_entity_id,
    CASE
        WHEN revisednosuffix = 'possible_match' THEN 1
        ELSE 0
    END AS is_possible,
    revisednosuffix,
    lev_greater,
    Jaro_greater
FROM candidate_revised;
-- Summarize payer entities and variants
SELECT payer_entity_id,
    count(*) AS canonical_cnt,
    sum(is_possible) AS possible_cnt
FROM payer_entity
WHERE payer_entity_id IS NOT NULL
GROUP BY payer_entity_id
ORDER BY canonical_cnt DESC
LIMIT 20;
-- Sanity check for multiple distinct normalized match keys per entity
SELECT payer_entity_id,
    count(DISTINCT entity_key) AS distinct_match_norm
FROM payer_entity
WHERE payer_entity_id IS NOT NULL
GROUP BY payer_entity_id
HAVING count(DISTINCT entity_key) > 1;
-- Create payer_variantinfo view to extract variant types and numbers
CREATE OR REPLACE VIEW payer_variantinfo AS
SELECT payer_entity_id,
    source_key,
    entity_key,
    revisednosuffix,
    regexp_extract(source_key, '\d+') AS variant_number,
    CASE
        WHEN source_key LIKE '%ppo%' THEN 'PPO'
        WHEN source_key LIKE '%pos%' THEN 'POS'
        WHEN source_key LIKE '%adv%' THEN 'ADV'
        WHEN source_key LIKE '%hmo%' THEN 'HMO'
        WHEN source_key LIKE '%dsnp%' THEN 'DSNP'
        WHEN source_key LIKE '%medicaid%' THEN 'MEDICAID'
        WHEN source_key LIKE '%marketplace%' THEN 'MARKETPLACE'
        WHEN source_key LIKE '%epo%' THEN 'EPO'
        WHEN source_key LIKE '%medicare%' THEN 'MEDICARE'
        WHEN source_key LIKE '%outpatient%' THEN 'OUTPATIENT'
        WHEN source_key LIKE '%exchange%' THEN 'EXCHANGE'
        ELSE NULL
    END AS variant_type
FROM payer_entity;
-- Summarize variant types and their counts
SELECT DISTINCT variant_type,
    COUNT(*) AS cnt
FROM payer_variantinfo
WHERE variant_type IS NOT NULL
GROUP BY variant_type
ORDER BY cnt DESC;
--- Analyze tagging statistics in payer_variantinfo
SELECT COUNT(*) AS total_rows,
    COUNT(variant_type) AS tag_rows,
    COUNT(variant_type) * 1.0 / COUNT(*) AS tag_ratio
FROM payer_variantinfo;
--- Summarize matched records in payer_entity
SELECT COUNT(*) AS matched_records
FROM payer_entity
WHERE revisednosuffix IN ('strong_match', 'possible_match');
SELECT COUNT(*) AS total_rows,
    COUNT(variant_type) AS tag_rows,
    COUNT(variant_type) * 1.0 / COUNT(*) AS tag_ratio
FROM payer_variantinfo;
--- Summarize variant types and their counts
SELECT variant_type,
    COUNT(*) AS cnt
FROM payer_variantinfo
WHERE variant_type IS NOT NULL
GROUP BY variant_type
ORDER BY cnt DESC;
CREATE OR REPLACE VIEW confidence AS -- Calculate confidence scores for matches
SELECT c.*,
    (
        0.4 * lev_greater + 0.3 * jaro_greater + 0.3 * reversed_nosuffixscore
    ) AS confidence
FROM candidate_revised c;
-- Create final payer_general view combining confidence scores and variant info
CREATE OR REPLACE VIEW payer_general AS
SELECT c.PAYERS_INFO_PAYER_NAME,
    c.match_name,
    c.revisednosuffix,
    v.payer_entity_id,
    c.confidence,
    c.lev_greater,
    c.reversed_nosuffixscore,
    c.jaro_greater,
    v.variant_type,
    v.variant_number
FROM confidence c
    LEFT JOIN payer_variantinfo v ON c.canonical_nosuffix = v.source_key
    AND c.revisednosuffix = v.revisednosuffix;
-- Create final payerprice_mapping view
CREATE OR REPLACE VIEW payerprice_mapping AS
SELECT DISTINCT PAYERS_INFO_PAYER_NAME,
    match_name,
    revisednosuffix,
    payer_entity_id,
    confidence,
    lev_greater,
    reversed_nosuffixscore,
    jaro_greater,
    variant_type,
    variant_number
FROM payer_general
ORDER BY CASE
        revisednosuffix
        WHEN 'strong_match' THEN 1
        WHEN 'possible_match' THEN 2
        WHEN 'reject' THEN 3
        ELSE 4
    END,
    confidence DESC NULLS LAST;
-- Summarize final matching results
SELECT revisednosuffix,
    COUNT(*) AS cnt,
    COUNT(*) * 1.0 / SUM(COUNT(*)) OVER () AS pct
FROM payer_general
GROUP BY revisednosuffix;
-- Count distinct payers matched as strong matches
SELECT COUNT(DISTINCT PAYERS_INFO_PAYER_NAME)
FROM payer_general
WHERE revisednosuffix = 'strong_match';
-- Summarize overall matching statistics
SELECT COUNT(DISTINCT PAYERS_INFO_PAYER_NAME) FILTER (
        WHERE revisednosuffix = 'strong_match'
    ) as strong_match,
    COUNT(DISTINCT PAYERS_INFO_PAYER_NAME) FILTER (
        WHERE revisednosuffix = 'possible_match'
    ) as possible_match,
    COUNT(DISTINCT PAYERS_INFO_PAYER_NAME) FILTER (
        WHERE revisednosuffix IN ('strong_match', 'possible_match')
    ) as total_match,
    ROUND(
        COUNT(DISTINCT PAYERS_INFO_PAYER_NAME) FILTER (
            WHERE revisednosuffix = 'strong_match'
        ) * 100.0 / (
            SELECT COUNT(*)
            FROM canonical
        ),
        2
    ) || '%' as strong_rate,
    ROUND(
        COUNT(DISTINCT PAYERS_INFO_PAYER_NAME) FILTER (
            WHERE revisednosuffix = 'possible_match'
        ) * 100.0 / (
            SELECT COUNT(*)
            FROM canonical
        ),
        2
    ) || '%' as possible_rate,
    ROUND(
        COUNT(DISTINCT PAYERS_INFO_PAYER_NAME) FILTER (
            WHERE revisednosuffix IN ('strong_match', 'possible_match')
        ) * 100.0 / (
            SELECT COUNT(*)
            FROM canonical
        ),
        2
    ) || '%' as total_rate
FROM payer_general;
-- Inspect sample rejected payers
SELECT DISTINCT source_key
FROM payer_entity
WHERE revisednosuffix = 'reject'
ORDER BY RANDOM()
LIMIT 50;
-- Identify unmatched match names
SELECT DISTINCT m.match_name,
    m.match_norm
FROM match_names m
    LEFT JOIN payer_entity p ON m.match_norm = p.entity_key
WHERE p.entity_key IS NULL;
-- Summarize unmatched canonical payers
SELECT COUNT(DISTINCT source_key) AS unmatched_canonical
FROM payer_entity
WHERE payer_entity_id IS NULL;
-- Analyze unmatched payer types
SELECT DISTINCT CASE
        WHEN source_key LIKE '%allplans%' THEN 'allplans'
        WHEN source_key LIKE '%medicaid%'
        OR source_key LIKE '%medicare%' THEN 'government_program'
        WHEN source_key LIKE '%ppo%'
        OR source_key LIKE '%hmo%' THEN 'plan_type'
        ELSE 'other'
    END AS unmatched_type,
    COUNT(*) AS cnt
FROM payer_entity
GROUP BY unmatched_type
ORDER BY cnt DESC;
-- Inspect multiple matches per canonical payer
SELECT canonical_nosuffix,
    COUNT(*) as num_matches,
    array_agg(
        match_norm
        ORDER BY lev_greater DESC
    ) as all_targets,
    array_agg(revisednosuffix) as all_decisions
FROM candidate_revised
WHERE revisednosuffix IN ('strong_match', 'possible_match')
GROUP BY canonical_nosuffix
HAVING COUNT(*) > 1
ORDER BY num_matches DESC
LIMIT 20;
-- Inspect duplicate matches
SELECT canonical_nosuffix,
    match_norm,
    revisednosuffix,
    lev_greater,
    jaro_greater,
    COUNT(*) as duplicate_count
FROM candidate_revised
WHERE revisednosuffix IN ('strong_match', 'possible_match')
GROUP BY canonical_nosuffix,
    match_norm,
    revisednosuffix,
    lev_greater,
    jaro_greater
HAVING COUNT(*) > 1
ORDER BY duplicate_count DESC
LIMIT 20;
--- Summarize average scores for strong matches
SELECT 'strong_match' AS category,
    AVG(lev_greater) AS avg_lev,
    AVG(jaro_greater) AS avg_jaro,
    AVG(reversed_nosuffixscore) AS avg_containment,
    AVG(confidence) AS avg_confidence,
    MIN(confidence) AS min_confidence
FROM payer_general
WHERE revisednosuffix = 'strong_match';
--- Summarize average scores for possible matches
SELECT 'possible_match' AS category,
    AVG(lev_greater) AS avg_lev,
    AVG(jaro_greater) AS avg_jaro,
    AVG(reversed_nosuffixscore) AS avg_containment,
    AVG(confidence),
    MAX(confidence) AS max_confidence
FROM payer_general
WHERE revisednosuffix = 'possible_match';
-- Create payer_summary view to aggregate matches by entity
CREATE OR REPLACE VIEW payer_summary AS
SELECT payer_entity_id,
    MIN(match_name) AS summary_name,
    COUNT(*) AS matched_records,
    COUNT(*) FILTER (
        WHERE revisednosuffix = 'strong_match'
    ) AS strong_match_cnt,
    COUNT(*) FILTER (
        WHERE revisednosuffix = 'possible_match'
    ) AS possible_match_cnt
FROM payerprice_mapping
WHERE payer_entity_id IS NOT NULL
GROUP BY payer_entity_id
ORDER BY matched_records DESC;
-- Summarize overall matched records
SELECT COUNT(*) AS entity_cnt,
    SUM(matched_records) AS total_records
FROM payer_summary;
-- Export final payerprice_mapping to CSV
COPY (
    SELECT *
    FROM payerprice_mapping
) TO '/Users/gaoyingzi/payerprice/Re_PayerPriceIntroductions/PayerPrice_mapping.csv' (HEADER, DELIMITER ',');