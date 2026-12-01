# Notes API

## Summary

Build the notes endpoints.

## Acceptance Criteria

- [ ] `POST /api/notes` with title `First` returns 201 with the `note` object.
- [ ] `GET /api/notes` returns 200 with a `notes` array.
- [ ]   A missing title returns 422   with the message `title can't be blank`.
- [ ] The register response has exactly the keys `email`, `token` and `username`.

## Technical Context

An unknown note id returns 404 from the lookup helper.
The notes helper is shared with the page.

## Out of Scope

- Comments
