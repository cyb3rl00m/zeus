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

## Requirements: what the user said, and what an expert would expect

Small models build what was asked and miss what was assumed. Before the checklist:

- List every requirement from the user as R1, R2, ... in their words and values.
- Then ask yourself: "What would an experienced developer or user of this kind of software expect that the user did not say?" List 3-8 of them as E1, E2, ... Examples: a Tetris clone needs lock delay, the 7-bag randomizer and wall kicks; a CLI tool needs `--help`, clear errors and non-zero exit codes; a tray app needs to survive the device disappearing. Skip anything the user ruled out or that would double the work.
- Every R and E must be covered by a checklist step, and that step's check must prove it.

## Sections

1. **Goal**: one or two lines.
2. **Requirements**: R1... from the user, E1... expert expectations.
3. **Decisions**: stack, file layout, exact values from the user (sizes, speeds, colors, names). No "maybe" or "consider".
4. **Checklist**: `- [ ]` steps as above, each naming the R/E it covers. The last step is always: "Acceptance: check every R and E against the code and real output, then run the `review` subagent (plans with 4+ steps)."
5. **Notes**: how to run and test, known pitfalls.

Keep it under 150 lines. Show the plan to the user and wait for an OK before coding when the user asked to review it.
