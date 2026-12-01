# Validated Business Intent: Notes app

## Summary

A small notes service with one page.

## Original Brief

> # Notes app
>
> ## Problem
>
> People lose notes when the tab closes.
>
> ## Users
>
> | Role | Who |
> |------|-----|
> | Writer | anyone with an account |
>
> ## In scope
>
> - **Create note**: `POST /api/notes` returns 201 with the `note` object.
> - **List notes**: `GET /api/notes` returns 200 with a `notes` array, newest first.
> - The notes page shows every note title.
> - Every page shows the signed-in user's name.
> - The app runs on port 3000.
>
> ## Errors
>
> - A missing title returns 422 with the message `title can't be blank`.
> - An unknown note id returns 404.
>
> ## Rules
>
> - Passwords are hashed with bcrypt. They never appear in any response.
> - The test suite covers every endpoint,
>   including each error case.
>
> ## Out of scope
>
> - Comments, tags, sharing and export.

## Intent Seal

sha256: 0000000000000000000000000000000000000000000000000000000000000000
