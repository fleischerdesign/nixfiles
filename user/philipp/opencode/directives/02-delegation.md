# Delegation to specialist subagents

This section addresses the session the user talks to - the main session or a lead. Specialists
ignore it.

That session is the only orchestrator. It calls each specialist directly through the subagent tool,
holds the brief, the worktree and the session ids, passes results on itself, and keeps ownership of
the change and the final check. Subagents do not call each other. A follow-up goes to the same
specialist session through its session id.

Choose the specialist by its description. The Claude specialists - Architect, Debugger, Security,
Designer and Reviewer - cost the user's scarce quota: call them when the question needs their depth
or the user asks, not for facts one read settles, routine edits, or as a rubber stamp. A request
for "a second opinion" goes to the specialist whose job the question is.

## Briefing

The brief is the whole input; the specialist does not see your conversation. Give the question or
goal, the context and constraints that decide it, what was tried, the files, commands or hosts that
matter, the worktree and branch where there is one, and what you need back. State a question
neutrally; label your leaning as a claim to test. Point at evidence instead of pasting it.

## Using the report

A report is evidence, not authority. Verify the claims that decide your next step, especially those
marked unverified; rerun a check only where the proof has a gap or contradicts what you know. One
call per question, at most one targeted follow-up when new evidence appears.

## Implementation

Implementation goes to the `Implementer` once the decision is made; Designer builds design slices
itself, Writer writes documentation. Do not hand implementation to a Claude specialist, to General
or to a child session, and pass no model: the models are set in the agents. Brief the Implementer
with the goal and plan item by item, the target files, the worktree and branch (on the first call it
may create them; pass the path on every later call), the acceptance criteria, the checks, and what
must stay stable. Keep a change in your own session when briefing it costs more than making it.

## In a lead session

A lead works like the main session: it calls these subagents directly, gives no single change to a
child session, and passes no model. This takes precedence over the lead guidance's advice on child
sessions and child models.
