# Payer Entity Resolution & Mapping  
### SQL-Driven Deterministic + Similarity Hybrid Pipeline

---

## Overview

This project implements a **rule-driven Entity Resolution (ER) pipeline** to map noisy healthcare payer records (~39K canonical entries) against a curated payer reference set (135 entities).

The system is fully SQL-driven (DuckDB / Snowflake compatible) and prioritizes **precision, traceability, and reproducibility** over black-box ML approaches.

---

## Objectives

- Maximize entity-level precision
- Preserve canonical source traceability
- Separate entity resolution from variant enrichment
- Apply interpretable, distribution-driven thresholds
- Maintain SQL-based reproducibility

---

## Problem Characteristics

Canonical payer names include:

- Corporate suffix noise (LLC, Inc, Services, etc.)
- Plan variants (PPO, HMO, Medicare, Marketplace)
- Numeric identifiers
- Formatting inconsistencies
- Extended branch information

Reference file:

- Shorter normalized payer names
- Treated as entity ground truth

Primary challenge:

> Reduce prefix-driven false positives while preserving recall.

---

## Pipeline Architecture

### 1.Normalization

- Lowercasing
- Special character removal
- Controlled whitespace normalization
- Creation of no-space blocking key

Blocking key:

substr(canonical_nospace, 1, 4)
### 2.Deterministic Abbreviation Expansion

Structured mapping rules applied for known patterns:

- BCBS → Blue Cross Blue Shield  
- UPMC  
- MVP  
- UHA  
- OSU  

Pattern-based substitution ensures standardization before similarity scoring.


### 3.Similarity Scoring

Three complementary signals:

| Metric          | Purpose                         |
|-----------------|---------------------------------|
| Levenshtein     | Global edit distance            |
| Jaro-Winkler    | Prefix-sensitive similarity     |
| Containment     | Hierarchical inclusion logic    |


### 4. Threshold Design (Distribution-Based)

Thresholds were derived from empirical similarity distribution analysis.

#### Strong Match
- Levenshtein ≥ 0.6  
- Jaro-Winkler > 0.8  
- Containment ≥ 0.7  

#### Possible Match
- Levenshtein ≥ 0.5  
- Jaro-Winkler ≥ 0.7  
- Containment ≥ 0.4  

#### Otherwise
Reject

### 5.Composite Confidence Score

Used only for ranking (does not override classification):

confidence =0.4 * levenshtein + 0.3 * jaro + 0.3 * containment

### 6. Virtual Entity ID Assignment

Stable entity identifiers were generated using:

```sql

md5(match_norm)
```
Design considerations:

One-to-one entity assignment validation
Reproducible ID generation across environments


### 7. Variant Enrichment (Post-Resolution)

Variant extraction was performed after entity resolution to avoid contaminating match logic.

Extracted features:

Plan type indicators

Numeric identifiers

Marketplace tags

Variant tagging coverage: ~33% among matched entities.

## Results Summary

From ~39K canonical records:

| Category        | Coverage |
|---------------|----------|
| Strong Match   | 1.84%    |
| Possible Match | 6.23%    |
| **Total Matched** | **8.05%** |
| Rejected       | 91.95%   |

### Performance Assessment

- **High precision orientation**: Strong match tier shows clear similarity separation, minimizing false positives.
- **Controlled recall trade-off**: Total coverage (8.05%) reflects conservative threshold design prioritizing match reliability.
- **Prefix bias mitigation effective**: Containment adjustment reduced structurally misleading prefix matches.
- **Confidence stratification validated**: Composite scoring created measurable separation between Strong and Possible matches.
- **Enrichment effectiveness**: ~33% of matched entities yielded structured variant metadata.

## Design Principles

Precision prioritized over recall

Interpretability over black-box ML

Separation of resolution and enrichment

SQL-first reproducibility

Distribution-driven rule tuning

Iterative validation

## Tech Stack

DuckDB

Snowflake-compatible SQL

CTE-based modular pipeline

Window functions

Pattern matching

Levenshtein and Jaro-Winkler similarity functions

## Limitations

Manually tuned thresholds

No probabilistic ER implementation

No token-weighted similarity scoring

## Future Improvements

Fellegi-Sunter probabilistic ER model

TF-IDF token similarity

Graph-based entity clustering

Threshold sensitivity analysis

Automated hyperparameter optimization

## Disclaimer

This repository contains SQL logic only.
No raw data included due to confidentiality.

