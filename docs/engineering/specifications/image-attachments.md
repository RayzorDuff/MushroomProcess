# Design: image attachments for Lots, Products and events (#13)

Status: proposed. Nothing here is installed. No migration, no storage bucket, no interface and no upload path exists yet; this document fixes the contract a later implementation must meet and the tests it must pass. Each gate marked **operator** needs explicit approval.

#13 asks for images at process transitions: the medium before and after harvest, the fruits themselves, trays before and after the freeze dryer, a contaminated block when it is marked contaminated, grain and substrate bags through the process, and gnat population before and after a treatment. All of these are evidence attached to something that already exists — a Lot, a Product or the event that recorded the transition.

## Decisions

### 1. An attachment belongs to a record, and the event is the anchor when there is one

The useful question is never "what images exist" but "what did this block look like when it was marked contaminated". So an attachment references an entity — Lot, Product or Item — and, where the image documents a transition, the `events` row for that transition. The existing event is the anchor; no parallel timeline of images is created, and no attachment invents a transition that the event log does not record.

An attachment carries a **capture role** (`before`, `after`, `subject`, `defect`, `reference`) and a free-text note. Role plus event is what makes "before and after" answerable without parsing a caption.

### 2. PostgreSQL stores the contract, not the bytes

The database holds one row per attachment: what it is attached to, the role, the event, the capture time, who recorded it, the content type, the byte size, a content hash and a storage key. The bytes live behind a storage interface. Reasons: a 19 MB Appsmith export and a PostgreSQL backup are already the recovery path, and growing the database by image volume changes the recovery characteristics of the whole system for a feature that is documentation.

The content hash is mandatory and is how a re-upload of the same file is recognized rather than duplicated.

### 3. One storage interface, named in settings, with no provider assumed

The implementation defines `attachment_storage.*` settings in the #91 registry — base URI, provider key, maximum bytes, allowed content types — and the rest of the system only ever handles a storage key. Whether that resolves to a filesystem path on the application host, an S3-compatible bucket or something RootedOps provides is an installation decision, not a schema decision, and changing it must not require a migration.

There is no existing blob storage in MushroomProcess, so the provider is an **operator** gate. Nothing in this design picks one, and none of the staged tests needs one: they exercise the contract with synthetic keys and synthetic files.

### 4. Upload and serving cross n8n; the operation stays one transaction

Per the integration architecture, PostgreSQL owns the record and n8n owns the external boundary. The upload flow is: the interface sends the file to an authenticated n8n endpoint, which stores the bytes and calls one PostgreSQL function that validates and records the attachment in a single transaction with its event link. A stored object with no row is reconcilable; a row with no object must be impossible, so the row is written last and the function verifies the key it is given.

Serving follows the same boundary: the database hands out a storage key, never a credentialed URL.

### 5. Deletion is redaction with a receipt

An attachment row is not deleted by an ordinary operator action. Removing an image marks the row redacted, with operator and reason, and queues the object for removal. The contamination photo that justified a disposition is evidence, and evidence that can vanish without a trace is not evidence.

### 6. No faces, no people, and that is enforced by policy not by inference

The images #13 describes are of material and equipment. The implementation must not add face detection, person recognition, location inference or any other analysis of image content, and the attachment record carries no subject identity field. An operator who photographs a person is a matter for the operator policy the feature documents, not something the schema should pretend to detect.

EXIF — which carries GPS coordinates, device serials and timestamps — is stripped at the storage boundary before an object is written, and only the capture timestamp is carried forward into the row. That is the one content-level rule, and it exists because the alternative is silently storing the location of a cultivation site.

### 7. Images are attachments, never inputs to a decision

No contamination call, no lineage edge, no yield number and no disposition may be derived from an image or from its presence. An attachment can accompany the event that records a decision; it cannot be the record of one. This keeps the lineage rule intact: relationships stay explicit, and a photograph is not a relationship.

## Proposed model

Sketch only.

```text
attachment
  nocopk
  entity_type            lot | product | item
  entity_nocopk
  event_nocopk           nullable, the transition this documents
  capture_role           before | after | subject | defect | reference
  captured_at
  recorded_by, recorded_at
  storage_key            unique, opaque to the database
  content_type, byte_size, content_sha256
  note
  redacted_at, redacted_by, redaction_reason

mp_attachment_record(jsonb)     one transaction: validate, link the event, insert
mp_attachment_redact(...)       mark redacted with operator and reason, queue removal
v_attachment_for_entity         what an entity's gallery reads
v_attachment_transition_pairs   before/after pairs for one event
```

## Test plan (to be written with the implementation)

`schema/pgsql/tests/NNN_image_attachments.sql`, rollback-only. **Synthetic files only**: a generated solid-color PNG and a generated JPEG written by the test fixture, plus synthetic storage keys. No photograph of any real Lot, site, person or product is used at any point, in tests or in fixtures.

1. **Recording.** One call records an attachment against a Lot, a Product and an Item, with and without an event; the row carries role, hash, size, content type, operator and capture time.
2. **The event anchor.** An attachment naming an event that does not belong to the entity is refused; the transition-pair view returns the before and after images of one harvest event as a pair.
3. **Validation.** A content type outside the configured allowlist, a size over the configured maximum, a blank storage key, a missing hash and a duplicate storage key are each refused, each with its own error.
4. **Idempotency.** Recording the same hash against the same entity, role and event twice does not produce a second row.
5. **Redaction.** Redacting marks the row with operator and reason and removes it from the gallery view while the row and its receipt remain; deleting the row outright is refused.
6. **No content inference.** The contract exposes no subject, face, person or location field; a storage function given metadata it was not asked for stores none of it, asserted column by column.
7. **No decision derived from an image.** Recording or redacting an attachment changes no Lot status, no disposition, no lineage edge and no quantity, asserted by comparing the full state of the fixture entities before and after.
8. **Settings.** Limits come from the `attachment_storage.*` registry entries and a changed setting changes the refusal boundary, not a hard-coded constant.

Plus an n8n-side contract smoke, in the style of the existing fulfillment smokes, that runs against a synthetic generated file and a stub storage target: EXIF present in the input is provably absent from what is handed to storage, and a failed store writes no row.

## Gates

- **operator** — the storage provider and where objects live, including whether image volume is inside the existing backup and recovery scope. Nothing is implemented before this is answered; it determines the retention and recovery story, not just a URI.
- **operator** — a retention policy for attachments, which should be decided the way #81's scan retention was: explicitly, written down, and applied by an operator action rather than a timer.
- **operator** — the policy statement that operators photograph material and equipment, not people.
- The interface for capture and gallery display touches `appsmith/MushroomProcess.json`, currently being rewritten under #224; the schema and n8n contract land first.

## Not in this design

Any image analysis, automatic contamination detection, yield estimation from photographs, or any use of attachments as training data. A marketing gallery, which is a storefront concern and belongs to ERPNext or the site, not to cultivation records.
