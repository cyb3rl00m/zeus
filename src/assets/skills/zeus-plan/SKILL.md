---
name: zeus-plan
description: Write a PLAN.md that a local model can finish fast and correctly. Load before planning any new project or big feature.
---

# Writing PLAN.md

Every token you write costs time on local hardware. A good plan is short, concrete and sized to the job.

## Size the plan to the project

- Small app or game (one file, under ~500 lines): at most 6 steps.
- Normal app or feature: 6-10 steps.
- Big project: 10-15 steps, grouped into milestones the user can test.

## Each step

- One feature or one part of a file, small enough to finish in one go.
- Ends with ONE concrete check: a command (`zeus_verify`, a test, running the program) or what the user should see in the browser or app.
- Names the files and functions it touches.

## Tests: only as much as needed

- Default check: `zeus_verify` (syntax, lint, build) plus a manual check by the user.
- Write automated tests for logic that is easy to get wrong: parsers, money, physics, collisions, state machines, data conversions.
- Do NOT build a big test harness (fake browser, mocked DOM, mocked audio) unless the user asks for it. It can take as long as the app itself.

## Sections

1. **Goal**: one or two lines.
2. **Decisions**: stack, file layout, exact values from the user (sizes, speeds, colors, names). No "maybe" or "consider".
3. **Checklist**: `- [ ]` steps as above.
4. **Notes**: how to run and test, known pitfalls.

Keep it under 150 lines. Show the plan to the user and wait for an OK before coding when the user asked to review it.
