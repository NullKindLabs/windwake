# Less waiting between steps

Most of the time of a task is the model thinking. Two things keep the rest short.

## Steps start while the reply still comes in

`ReplyStream` reads the reply as it arrives and hands over each step the moment its JSON is closed, by the same rules as `AgentPrompt.parsePlan`. `AgentLoop` runs such a step early only when all of this is true:

- it is a drawing, placing windows, opening an app that may be opened, finding, scrolling, typing without Return, or a click on a tab, link, row or field;
- no question would be asked for it, and it is not risky, whatever approvals are switched off;
- the screen is the one the model was shown, nobody has paused, corrected or added words, and the splitter has let the task go.

Everything else, buttons included, waits for the whole reply. When the reply is complete it is compared with what already ran; a step never runs twice, and a drawing that came out differently is drawn again. A drawing that breaks off is taken away, and older ones are cleared only once the new one is complete.

A request may be asked twice when the first answer is slow. `StreamArbiter` decides under one lock which attempt is heard, may act and counts. Once a step of one attempt has run, no other attempt is used.

## The screen is looked at once, not several times

`ScreenRest` decides when a screen has settled. It reads at once and waits for the app's own notices instead of a fixed time. New spinners and pages that are not loaded are waited for, but at most 1.2 s after nothing moves any more. The short way (about 0.2 s for a step that changes nothing) is taken only when the control for the next step is there and stays in its place.

`StepClock` measures it: last word, request sent, first word of the reply, first thing seen, each look and each wait. Nothing of what is on the screen is kept.

## Placing windows and drawing

`WindowArranger` places windows and reads back where they are; "done" is said only when they are there. One order runs after the other, each has a time limit, and the last one can be undone. `ScreenOrder` understands the plain English orders without a model and gives up on anything with one more word in it.

`Sketch` draws on a clear panel over each screen that takes no clicks. It keeps at most ten drawings, and nothing at all once they are cleared.

## Checks

`Openfall --check-waits`, `--check-windows`, `--check-sketch` (debug build) and the suites `StreamTests`, `RestTests`, `WindowTests`, `SketchTests`.
