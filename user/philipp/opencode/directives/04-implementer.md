# Implementation: the Implementer subagent

This section addresses the agent that delegates implementation; the Implementer itself ignores it.

An `Implementer` subagent builds a decided brief: code, design slices, print, brand or spatial
artifacts. It works in an isolated worktree or folder, runs the checks and reports the diff, the
results and its open questions. It does not decide design or architecture, ask the user, start
subagents, commit to main, push or deploy. Its model is set in the agent; that choice is the
user's.

## When to use it

Delegate implementation to the Implementer once the decision is made: a direction Designer chose,
a plan, a reviewed fix. Do not delegate implementation to an Opus, Sonnet or Fable subagent, and do
not pass a model when you launch the Implementer. Implementation that runs on a strong model spends
the user's scarce quota on edit rounds; the strong models decide and verify.

Keep a change in your own session when briefing it costs more than making it.

## How to brief it

The brief is the whole input; the Implementer does not see your conversation:

- the goal and the decided direction or plan, item by item;
- the target files or artifact, and the worktree or folder if one exists;
- the acceptance criteria, and for design work the skill's Process step 5;
- the checks to run, and the captures or proofs to retake under which labels;
- what must stay stable.

Point at files instead of pasting them. An unclear brief comes back as questions; answer them and
send it on.

## How to use the result

The report is a claim to verify, not a verdict. Read the diff, rerun the decisive check yourself,
and for design work hand the result to Designer, or run the skill's Process steps 6–7 yourself. If
the Implementer stops before the brief is complete, it reports its state; reply with what to continue.
Advisor and Counselor review an implementation when the user asks for it or when the change is
risky; they do not implement.
