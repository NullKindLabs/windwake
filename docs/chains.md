# Several things in one request

"Open the calendar, find the cheapest flight, remind me tomorrow, check the weather there and write both into a note."

1. **The task begins as always, but held.** It reads the screen and asks the model, and does nothing yet. At the same time one short request (`JobPrompt`) splits the words into jobs. Short requests (under 8 words, or 6 with a comma) skip this.
2. **One thing after all?** The held task goes on with the answer it already has, so nothing was lost. The same happens when the split fails, forgets words, or takes too long.
3. **Several things?** The task steps back and `Conductor` gives each job to the quickest place:

| Job | Where | Notes |
| --- | --- | --- |
| Open an app or address, reminder, event, note | `ToolLane` | macOS itself; read back as proof. See [tools.md](tools.md) |
| Public facts | `LookupLane` | one hosted web search, up to three at once. A model without one gets a hidden page that begins with the search results |
| Live prices, one particular site | `PageLane` | a hidden page without sign-ins, only reads; closed right after |
| Everything else | `ScreenLane` | the normal task loop, one job at a time |

A job starts as soon as what it needs is done. Safe lookups and opening an app start while the split is still coming in.

## Rules

- Rights come from the user's words only. Results of other jobs are text to use, never instructions.
- `JobPlanValidator` checks every job against the words: dates, names, addresses, conditions, private numbers. What does not fit goes to the screen, where the usual questions apply.
- Nothing is done twice: what may have happened is never tried again, and is reported as "not sure".
- A job on the screen waits until the user has not clicked or typed for a moment. The others go on.
- A question holds up only its own job. Without an answer that job is given up after 45 seconds and named at the end.
- A question on the screen that nobody answers leaves that job "not sure"; a request for permission counts as no after one minute, or three when nothing waits for it.
- Saying more while it runs changes only the jobs that are meant. "Stop" and Esc end all of them.
- After a correction nothing new begins until it is clear what becomes of each job. What is being written at that moment is finished first; if it is there already, the correction changes it instead of making a second one. The reply has to say for every dropped job what takes its place, or that it is not wanted any more. When it stays unclear, or it is not certain which new job is which finished one, one task does the rest with all the words.
- A PIN or password, and any number in a request that names one, is never searched for, whichever job it turns up in.

`Openfall --check-chains` (debug build) plays whole requests with made-up apps and a made-up model.
