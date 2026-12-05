# scFAIR: Single-Cell Genomics Data Standardization Initiative

## Overview

scFAIR is an initiative to standardize single-cell genomics data and promote findable, accessible, interoperable, and reusable (FAIR) single-cell data. Our goal is to build a collaborative platform that supports and disseminates open research data (ORD) practices within the single-cell genomics community. This platform will enable researchers to upload, annotate, and access single-cell data and associated metadata, ensuring that these data are useful to an increasing community of specialists and non-specialists.

## Background

Single-cell genomics has emerged as a transformative field within molecular biology, revolutionizing our understanding of cellular heterogeneity and paving the way for unprecedented insights into complex biological systems. As the quantity and diversity of single-cell data rapidly increase, the lack of clear reporting standards has led to multiple non-compatible datasets, limiting reusability. This presents challenges in making these data useful to the broader scientific community.

## Need for Standardization

To address these challenges, there is a critical need for:
- A centralized, standardized repository where researchers can collaboratively upload, annotate, and access single-cell data and associated metadata.
- Standardized methods for storing and annotating single-cell data, particularly regarding essential metadata. This includes:
  - Protocols
  - Normalization and pipeline characteristics
  - Cell type classifications and the methods used to classify them
  - Association between barcodes and annotations

Adopting systematic data-sharing practices and standards is integral to fostering transparency, reproducibility, and effective utilization of single-cell genomics data.

## Objectives

- Build a collaborative platform for sharing datasets and their metadata.
- Standardize the way data are shared across datasets.
- Promote communication and outreach to increase the relevance and implementation of these standards within the single-cell genomics community.

## Getting Started

To set up the project, run the following Rake commands in sequence (inside the website container, e.g. `docker compose exec website rake ...`):

    rake db:create db:migrate
    rake db:seed          # includes the list of ontologies to load (db/seeds.rb)
    rake obo:download     # downloads the current .obo releases to /data/scfair/ontologies (the repo's data/ontologies)
    rake obo:load_all     # parses them into ontology_terms, in order, and records each release version
    rake scfair:setup

The ontologies are used only to browse facets. The list in `db/seeds.rb` gives each file's official download URL and, where needed, a GitHub repository holding the same release file. `obo:download` falls back to that repository when the URL fails: from the biccsrv3 server, `raw.githubusercontent.com` and `github.com` is not always reachable, and the PURL for `hancestro-base.obo` returns 404. `ONLY=pato,cl` restricts `obo:download` and `obo:load_all` to some ontologies. `rake obo:versions` lists the loaded release of each ontology.

As an alternative to running the OBO parser on each ontology file, you can use the load_ontology.sh script to directly load a dump of the two ontology-related tables after adding the corresponding .csv files to the data directory.

## Operations

To replace the production database with the dev one (short downtime), see [SYNC_PROD.md](SYNC_PROD.md).

### Facets from h5ad metadata (via ASAP)

Dataset facets (cell type, tissue, developmental stage, disease, organism, sex, assay, suspension type) come from the source APIs first. When a dataset has h5ad files, ASAP validates them and extracts their cell metadata. scFAIR imports that metadata with the compliance checks and uses it to replace the API facets, including the number of cells per term (`n_cells` on the facet join tables).

```bash
docker compose exec website rake compliance_checks:import_from_asap   # QUEUE_VALIDATION=1 asks ASAP to validate files it has not checked yet
docker compose exec website rake h5ad_facets:import                    # DATASET_IDS=..., FORCE=1
docker compose exec website rake validate_datasets index_db
```

scFAIR runs no checks of its own: validation and compliance statistics (`/stats`) come only from ASAP's scFAIR checks, and the local ontologies are used only for browsing. `validate_datasets` sets each dataset's status from ASAP's checks of its h5ad files:
- `completed`: ASAP checked at least one file, whether it passed or not. The badge shows the result.
- `failed`: ASAP could not validate any of the files.
- `processing`: waiting for ASAP.
- `unverifiable`: the dataset has no h5ad file.

`completed` and `unverifiable` datasets are listed in search.

`scfair:setup` runs these steps. A dataset keeps its API facets until every one of its h5ad files has an ASAP check. From then on, the file is the reference for all facets (`datasets.facets_source` = `h5ad`): a category the file doesn't carry, or carries only as "unknown", is left empty rather than filled from the API. Single Cell Portal studies are read through `/site/studies/{accession}`; the study's h5ad file (the one ASAP validates) is stored, and only studies without an h5ad file get their facets from the SCP annotations API. When a source API changes a dataset, the parser rewrites its facets and the next `h5ad_facets:import` applies the h5ad metadata again.

### Elasticsearch

The stack runs Elasticsearch from `docker-compose.yaml` (currently **9.5.5**). The Rails app uses the `elasticsearch` Ruby gem (9.5.x) and talks to the service at `ELASTICSEARCH_URL` (`http://elasticsearch:9200` inside Compose).

#### Upgrade Elasticsearch

1. **Back up data** (production persists to `/data/scfair/elasticsearch` on the host). Copy or snapshot that directory before upgrading on a live instance.

2. **Pull and restart the search service** from the project root:

   ```bash
   docker compose pull elasticsearch
   docker compose up -d elasticsearch
   ```

3. **Watch startup** until the healthcheck passes:

   ```bash
   docker compose logs -f elasticsearch
   curl -s http://localhost:9200
   ```

4. **Refresh the website image** if `Gemfile` / `Gemfile.lock` changed:

   ```bash
   docker compose exec website bundle install
   docker compose up -d website
   ```

5. **Smoke-test search** in the UI or via the app. If indices are missing or mappings fail after a major jump, rebuild search from the database:

   ```bash
   docker compose exec website rake index_db
   ```

   That runs `search:setup_datasets`, `search:setup_ontology_terms`, and full reindex tasks for ontology terms and datasets.

#### Test environment

Use the test Compose file (Elasticsearch on host port **9201**):

```bash
docker compose -f docker-compose.test.yaml pull elasticsearch
docker compose -f docker-compose.test.yaml up -d elasticsearch
```

#### If the node fails to start after upgrade

- Read the first error in `docker compose logs elasticsearch` (often incompatible data from an older major version).
- Restore the backup of `/data/scfair/elasticsearch`, or stop Elasticsearch, remove the data directory only after confirming you can rebuild from `rake index_db`, then start a fresh node and run `index_db` as above.

---

Thank you for being part of the scFAIR initiative! Together, we can make single-cell genomics data more findable, accessible, interoperable, and reusable.
