# Skill: Create HTML Page

install.sh drops this skill into the agent's vault (`secondbrain/skills/`). It is
kept here too so you can read and edit it. When the user asks for a page / landing
(optionally with a design reference: image, brief, style description), the agent
builds it like this:

## Model
The HTML lives in `_layouts/<slug>.html`; the note `<slug>.md` is frontmatter only
(empty body — raw HTML in a note body is stripped).

## Steps
1. Slug: lowercase, words joined by underscore (`landing_page`, not `landing-page`).
2. File `_layouts/<slug>.html` — a full self-contained page: `<!DOCTYPE html>`, all
   CSS inline in `<style>`, no external dependencies. If given a design reference,
   follow it: palette, type hierarchy, grid, mood. Template vars available (Jet):
   `{{ note.Title() }}`, `{{ note.Description() }}`,
   `{{ note.M().GetString("key","default") }}`.
3. File `<slug>.md` — frontmatter only:
   ```
   ---
   layout: <slug>
   title: <title>
   slug: <slug>
   description: <one line>
   free: true
   ---
   ```
4. Run in the terminal: `/opt/data/sync`
5. Reply: "Done: {PUBLIC_URL}/<slug>".
