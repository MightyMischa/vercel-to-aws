# 01b-jobs-taxonomy.md — classify the jobs before you pick a scheduler

This is a separate decision from the compute choice, and it is usually made too casually
— "we have crons, AWS has a scheduler, done." That works for most of them and is
completely wrong for a few, and the few are the ones that reach humans.

Classify every background job before you choose anything.

---

## The two kinds

### Clock-anchored

Cleanup, aggregation, reconciliation. They run at a time, not because something happened.
In the source project: **22 of 26**.

These map onto a scheduler one-for-one. Nothing subtle.

Two things worth doing anyway:

**Prefer a dispatcher over one schedule per job.** The source project has 6 schedules, not
21, because the daily entry is a dispatcher that fans out to its 16 sub-jobs inside one
request. That is one container launch instead of sixteen — and, more importantly, it
keeps ordered pairs in their required order. A raw-data purge must not run before the
rollup that reads those rows, and two independent schedules cannot express that.

**Measure the runtime before you set the timeout.** The source project's daily run had
*never been measured* — only budgeted, at 300 s. That unmeasured budget is what sets the
load balancer's idle timeout to 350 s, which is a real infrastructure setting resting on
a guess. The measurement is cheap. Do it in phase 3 and end the speculation.

### Event-anchored durable sleeps

Started by a business event, sleeping for possibly weeks, revalidating state on wake,
cancellable when the triggering row is deleted, and atomically self-superseding when it
is updated. In the source project: **4 of 26** — appointment reminders, self-report
nudges, task reminders.

Verbatim from the assessment: *"These are **not cron jobs**: a run is started when an
appointment is created, **sleeps until 24 h before the start** (that can be weeks), checks
the current state on waking and then sends the reminder. If the appointment is moved or
deleted, the sleeping run must be **cancelled**; a newer version of the same appointment
automatically replaces the older one."*

Four properties, and all four must survive the move:

1. arbitrarily long durable sleep, anchored to a business event rather than a clock
2. revalidation of database state **on wake**, not at scheduling time
3. cancellation when the upstream row is deleted
4. atomic self-supersession when it is updated

---

## What can and cannot express the second kind

| Mechanism | Can it? |
|---|---|
| A plain delayed queue | **No.** The usual maximum delay is 15 minutes |
| A cron scheduler | **No.** There is no clock to anchor to |
| A scheduler with **named one-off schedules** | **Yes**, and 1:1 |
| A workflow-engine SaaS | Yes — that is what it is for. The question is whether you want the dependency |

The 1:1 mapping, if your scheduler has named one-off schedules:

| SaaS semantics | Scheduler equivalent |
|---|---|
| `sleepUntil(wakeAt)` | a one-off schedule `at(wakeAt)`, target = your queue or task |
| cancel on upstream deletion | `DeleteSchedule` on the cancellation event |
| self-superseding on the event key | `CreateSchedule` with `Name = eventKey` — **the same create overwrites atomically** |
| revalidation on wake | unchanged; the worker re-reads state, exactly as today |
| retries | delivery attempts plus a dead-letter queue; the scheduler adds its own retry window |
| runs survive restarts | inherent — the schedule lives at the provider, not in your process |
| cleaning up expired runs | `ActionAfterCompletion: DELETE`; one-off schedules clean themselves up |

*"No rebuilding of a workflow engine and no feasibility proof, but two API calls against
a service built exactly for this."*

---

## The decision this taxonomy actually makes

**Move the clock-anchored jobs during the migration. Leave the durable sleeps where they
are until after the cutover.**

Migrating a running durable-workflow engine — with sleeping runs weeks out, mid
platform-change — is a separate project (5–8 person-days in the source estimate). Keeping
it out of the migration is what lets that risk fail in isolation without blocking
anything. The incumbent SaaS keeps working unchanged from the new compute, because it
reaches your app over HTTP.

Run them in parallel until the new path has delivered without errors for some weeks. *"No
big-bang cutover."*

Write this down as a numbered decision in `MIGRATION.md`, because it will be questioned.

---

## Two traps in the scheduler itself

**The cron dialect is not Unix cron.** EventBridge cron has **six** fields and numbers
weekdays with **Sunday = 1**. A Unix expression pasted in unconverted lands on the wrong
day and nothing notices. Carry both forms in your configuration — the scheduler
expression and its Unix equivalent, side by side — and validate the field count in the
module.

**Turn jitter off.** A flexible time window sounds harmless, but if a job reports its own
schedule to a monitoring service, a 15-minute jitter makes that report a lie.

**Do not use an API-destination target for a long job.** It needs no container at all,
which is tempting — but API destinations impose a hard **five-second** client-execution
timeout on the endpoint. Against a job budgeting 300 s, every invocation times out and is
then retried up to 185 times against a job that is still running.

---

## Two alarms, not one

This is the part everyone skips, and it is why a migration can run for weeks with nothing
executing.

A scheduler counts a schedule **delivered** the moment the run request is accepted. A task
that then exits 1 is invisible to every scheduler metric. And a dispatcher that answers
HTTP 200 with a `failed` count in its body looks identical to a clean night.

So:

1. **A log-metric-filter alarm on a literal failure token** your runner prints — the "the
   job ran and failed" case.
2. **A target-error alarm** on the scheduler's own metric — the "nothing started at all"
   case.

And prove the filter pattern matches before you rely on it. A filter pattern is a literal
substring match over the raw line, and brackets are meaningful in the space-delimited
form, so a pattern like `"[run-cron-job] FAILED"` could plausibly match nothing and leave
the alarm permanently in OK. `aws logs test-metric-filter` settles it without a
deployment:

```bash
aws logs test-metric-filter --filter-pattern '"[run-cron-job] FAILED"' \
  --log-event-messages \
  '[run-cron-job] FAILED {"job":"x","ok":false,"httpStatus":401}' \
  '[run-cron-job] OK {"job":"x","ok":true,"httpStatus":200}'
```

Expect exactly one match, on the first message.

Two further runner details found the same way: **`fetch()` resolves at the headers**, so a
body-read timeout gets swallowed and scores as success — read the body with its own
timeout. And `process.exit()` can truncate the very line the alarm depends on — flush
first.

---

## What this step does not establish

It classifies the jobs and picks the mechanism. It does not tell you whether the jobs are
*currently running*, which is a separate question with an uncomfortable answer more often
than you would expect — see `00-inventory.md`, question 2. Check the scheduler's own
dashboard, per environment, before you plan a migration for work that may not be
happening at all.
