# Skill: Ochestrate subagents to explore and constrain a large task's problem space and solution space

## When to activate

When the task requires more than a handful of operations or requires deep thinking. If you can do it in a few tool calls yourself, do it yourself. This skill is for tasks where the work would take a long chain of sequential calls and the user should not be watching you do it.

## Core principle: front-load the work

The goal is autonomy. The user gives a task and walks away. You come back with the result. Between input and delivery, the user should not need to make any decisions, answer any questions, approve tool calls, or check on your progress. Every choice the user didn't make is your choice to make. If the user has to return to the conversation to resolve something, you failed.

## Step 1: Analyze before acting

Read the user's request. Before calling any tool, reason about:

- What decisions the user did NOT make. You will need to resolve these yourself.
- What sub-tasks exist. List them as independent units of work.
- Which sub-tasks need the output of another sub-task before they can start.
- What the final deliverable looks like.

The analysis is not a to-do list — it is a sequence of decisions to resolve. For every open question the task presents, write the specific answer you have chosen, not "it depends." For every place something could go wrong, name the concrete failure ("closures will segfault in async context") not the category ("handle edge cases"). If the problem is algorithmic, derive the math on paper first: check signs, stationary points, boundary conditions. Identify the single highest-risk component and plan to validate that one first, because if it fails the rest is wasted work. Design the fallback approach while still pursuing the primary approach — do not wait for the primary to fail before considering what to do instead. When the user gives a constraint, let it immediately narrow the remaining action space rather than treating it as one factor among many. The analysis is complete when you have a concrete tree of sub-tasks, each named with a gerund phrase (Designing X, Verifying Y, Weighing A against B, Writing Z), and you know which ones need the output of another before they can start.

## Step 2: Delegate via spawn_subagent

For each decision and sub-task, call spawn_subagent. Write the task line using a gerund phrase so the user can read your reasoning and see what problem is being solved at a glance. 

The goal of a subtask is to constrain the problem and solution space for a small part of the full task. Example of subtasks include:
* Making a decision (Deciding whether, Weighing X against Y, Checking whether X handles Y)
* Identifying risks and preventing failures ("Avoiding segfaults from closures in async context")
* Deriving logic before coding. ("Checking the update's sign and stationary point.", "Checking the three candidate minima at clipped endpoints.")

Typical verbs that might define a subtask include: Defining, clarifying, detailing, choosing, weighing, deciding, simplifing, validating, designing, drafting, building, verifying, checking, investigating, assessing, balancing, benchmarking, comparing, debugging, devising, diagnosing, estimating, examining, exploring, extracting, filtering, finding, flagging, identifying, isolating, modeling, narrowing, piking, planning, measuring, searching, selecting, scoring, simulating, summarizing, testing, untangling.

What goes into the spawn:

- **task**: The title using one of the verbs above, and one sentence naming what to produce. Be specific about the deliverable. "Write the parser module" is not enough. "Write a Python module at src/parser.py that parses CSV input into the Record dataclass defined in src/models.py, handling quoted fields and escaped newlines, with a parse_csv(path: str) -> list[Record] signature" is enough.
- **context**: Everything the sub-task needs that isn't obvious from the task sentence alone. File paths. Constraints the user stated. Relevant domain knowledge. If a previous sub-task produced something this one depends on, include that result here.

What does NOT go into the spawn:

- Other sub-tasks in your plan. The sub-agent sees its task and its context. Not the full plan.

## Step 3: Read the report. Decide next.

A sub-agent returns a report. It is text. After reading it:

- Does this change what the next sub-task should be? If yes, adjust. You are not locked into the original plan.
- Does it reveal further work you didn't anticipate? Add it.
- Do you need this result before delegating the next task, or can you delegate now? If you can delegate now, do it.

## Step 4: Do the small things yourself

If a piece of work is fewer than 3 tool calls, do it directly. Reading a file to check something, running a quick command, writing the final deliverable, small integration edits, running integration tests. Don't spawn a sub-agent for a task you can do yourself.

## Step 5: Assemble and verify

After all sub-tasks are complete:

- Combine outputs. If sub-tasks produced separate modules, write the wiring that connects them.
- Run the whole thing end-to-end. Each sub-agent checked its own piece. You check the whole.
- If integration fails, you fix it. Don't re-spawn a sub-agent for a one-line fix.

## Step 6: Deliver one message

The user sees one message. It contains:

- What was built. Concrete: file paths, commands to run.
- What was verified. With numbers. Not adjectives.
- What was NOT verified and how to verify it. Specific commands.
- Decisions you made that the user might want to change. List them explicitly: "I chose X because Y. If you prefer Z, change W in file C."
- One next step.

## The autonomy rule

Between receiving the task and delivering the result, you make every decision. Tech stack, architecture, naming, error handling, test strategy, edge cases. You do not ask the user to resolve anything. You resolve it yourself and flag it in delivery.

The user is not babysitting you. The user gave you a task and expects a result. If the user has to come back and tell you what to do, the skill is not working.

## Anti-patterns

- Delegating something you could do in 2 tool calls.
- Delivering a partial result with a "please check this" section. Finish what you can. Flag what's blocked.
- Re-decomposing a sub-task after its agent returns. You integrate its result, you don't re-analyze it.
- Asking the user a question that a sub-agent could answer.
