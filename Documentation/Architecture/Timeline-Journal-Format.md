# Timeline journal format

This page defines the on-disk format used by `TimelineJournal` in Gnostic v0.5.
ADR 0021 §5 defines the journal's role and recovery guarantees.

## File location

`gnostic serve` requires `GNOSTIC_STATE_HOME` or `--turn-log`. An explicit
`--turn-log` path uses its parent as the state home. Gnostic stores each Node's journals under:

```text
<state-home>/timeline-journals/<node-id>/timeline-<timeline-id>-v1.jsonl
```

The Node ID and Timeline ID use lowercase UUID strings. The journal directory
uses mode `0700`. Each journal file uses mode `0600`.

A Node creates the file of a Timeline with the first event that it appends.
Opening or reading a journal creates no file and changes no byte.

Only one Node can use a state home. `gnostic serve` holds a lock on
`<state-home>/.gnostic-node.lock` while it runs. A second Node stops at start
with a message that names the folder, and the process ID and host name of the
first Node. The operating system releases the lock when the Node ends, also
after a crash. The file stays, and nobody has to delete it.

## Record framing

Each record is one UTF-8 JSON value followed by a newline. The frame is:

```text
<checksum-hex> <unix-milliseconds> <record-json>\n
```

The checksum is a 64-bit FNV-1a value over the timestamp and JSON bytes. Gnostic
syncs each complete frame before `append` returns. The checksum detects
accidental damage. It does not provide tamper protection.

Each JSON record has these fields:

| Field | Meaning |
| --- | --- |
| `formatVersion` | Storage schema version. The current value is `1`. |
| `timelineID` | The Timeline that owns this event. |
| `replayEpoch` | The writer epoch for this event. |
| `sequence` | A contiguous, per-Timeline sequence number starting at `1`. |
| `timestamp` | The event timestamp, as a JSON number of seconds since 2001-01-01T00:00:00Z. |
| `causalSpanID` | The causal span. The field is absent for an event without a span. |
| `payload` | A Gnostic event or an ACP v2 session update. |

JSON UUID values, such as `timelineID` and `replayEpoch`, use the uppercase
form that Foundation encodes. The committed fixture
`Tests/Fixtures/TimelineJournal/timeline-v1.golden.jsonl` pins the frame, the
checksum, and the JSON shape of every payload kind. Its tests check the frame
against a checksum that is computed without the implementation.

The first append of a process to a journal first appends an epoch-start event
that names the previous epoch and sequence. In a new file, it names no epoch and
the sequence `0`. Normal events follow that epoch marker. A process that only
reads a journal starts no epoch. The journal store serializes all writers for
one Timeline in a Node.

## Event payloads

The payload records Timeline creation and rename, Workspace attachment changes,
Session transitions, Project changes, Turn admission and completion, permission
decisions, and ACP updates. A Session transition stores the session ID, Runtime instance ID,
state, Project kind, and exact `cwd`. A Turn admission stores its canonical
prompt digest, ACP version tag, content blocks, Turn sequence, and
`clientTurnID`.

From 0.7.0 two optional fields say whether the prompt of a Turn left the Node. A
Turn admission can hold `recordsDispatch: true`: the backend of the Turn stores a
dispatch record before it sends the prompt, and sends none when it cannot. A
Session transition can hold `dispatchedTurnID`, the Turn whose prompt follows.
The ACP backend writes it before each `session/prompt`. For a Session without a
prompt it is the transition that clears `unused`, and for a used Session it is
one more transition with the same values. A Node writes only a canonical
`clientTurnID` there, and it quarantines a Timeline whose record has another
value. A 0.6.0 Node ignores both fields.

The admission digest is the lowercase hexadecimal SHA-256 of the RFC 8785
canonical form of the document
`{"acpVersionTag": <tag>, "prompt": <content blocks>}`. The version tag is
`ACPv2Protocol.versionTag`. The Turn sequence is one more than the highest
sequence the Timeline has admitted, so it increases in admission order. A reader
recomputes the digest from the stored prompt and tag, and it quarantines the
Timeline when they disagree. A Turn completion stores the Turn's outcome:
`completed`, `endedUnspecified`, `cancelled`, `failed`, `insertionUnknown`, or
`unavailable`. From 0.7.0 a completion can also hold `reasonCode`, why the Turn
ended: the reason code of the last update of the Turn, for example `maxTokens` or
`refusal`. The field is optional. It has at most 64 bytes of ASCII letters,
digits, `.`, `_` and `-`. A Node writes no other value, and it quarantines a
Timeline whose record has one. A completion of an older Node, and of a Turn that
ended normally, has none. A 0.6.0 Node ignores the field. An ACP update stores the received `session/update` frame as a
JSON string in its `update` field. The string is the exact text of the line the
Runtime wrote, without its newline, as UTF-8 bytes. That includes a leading byte
order mark and a trailing carriage return when the Runtime wrote them. Gnostic
does not decode and encode the text again, so it keeps `_meta`, unknown update
kinds, fields that Gnostic's typed form of a known kind does not model, number
text such as `1.0` or `18446744073709551617`, duplicate keys, key order, and
spacing. Text that is not valid UTF-8 is not a line: the transport ends, as it
always has, and nothing is repaired or journaled.

The transport journals a `session/update` notification when its `sessionId` is a
string that is not empty, and its text is nested at most 128 levels deep. A
frame is journaled when its `update` is not an object, has no `sessionUpdate`,
or does not fit the fixed type of its kind. Gnostic's own consumers skip such an
update, and the Turn does not fail. The journal's `sessionID` field repeats the
frame's `sessionId`. A reader gets the typed form by decoding `params.update` of
the stored text. It must not treat the typed form as the record of the update.

These lines are not journaled. A line itself fails neither the transport nor a
Turn. Skipping one can still affect a Turn: a skipped prompt response ends the
Turn as `insertionUnknown` when its timeout expires, and a skipped idle
`state_update` can end the Turn as a failure.

- A `session/update` notification with no usable `sessionId` cannot belong to a
  Timeline. The transport logs a warning, which names no Runtime content.
- A message nested more than 128 levels deep. The transport measures the
  nesting of every line it reads, outside JSON strings, before it decodes the
  line. It logs a warning, which names no Runtime content, and skips the line.
  A response that is this deep is skipped too, so its request waits for its own
  timeout. The bound keeps a Runtime from overflowing a thread's stack with one
  frame. A line with a NUL byte is skipped the same way, because a decoder can
  read it as UTF-16 or UTF-32, and the measurement would not hold. The Workspace
  gateway applies both checks to a request body and answers HTTP 400.
- A `session/update` notification that names a Session that Gnostic does not
  know, for example the Session of a subagent. This includes one that arrives
  while a Session is being created for another Timeline. The backend logs one
  warning for each of the first 64 such Sessions, which names no Runtime content,
  and the connection stays.
- An update above the limit for a Session creation. The backend holds up to 1,024
  updates until the answer to `session/new` names the new Session, and drops the
  rest. If the new Session itself lost one, its creation fails and the connection
  stays. After the answer, the new Session has a limit of 1,024 updates of its
  own, until the journal has recorded them. If it loses one, the operation that
  created it fails before any prompt, and the backend closes the Session when the
  Runtime supports that. The
  connection stays, and the next Turn resumes or replaces the unused Session.
- A line that is not valid JSON-RPC is not a message. The transport drops it
  without a log entry, as it always has. That includes a frame too malformed to
  decode.

A reader also accepts the earlier shape of the `update` field, a JSON object
that holds the update. It reads that object as a typed update with no frame.
The committed fixture `timeline-v1.golden.jsonl` has both ACP payloads in this
shape.

The `update` object of an `acpUpdate` record also has a `protocolMajor` field. So has
each record of the Turn event log, and each update in it, a checkpoint included. A
`rawACPUpdate` record has none. Gnostic writes the number `3` there. A reader ignores the field, whatever its value, also when it is
absent (see [Schema changes](#schema-changes)).

A frame is part of its record, so the record is as large as the frame plus its
JSON escapes. The journal sets no limit on the size of a record. The transport
sets none on the size of a line, so a large frame is journaled whole. A frame
of N bytes takes more than N bytes of journal, up to six times N when it is
mostly control characters.

A Session transition can hold `unused: true`. It means that the Session accepted
no prompt, so it has no context. The backend writes it when it opens the
Session. Before it sends the first prompt, it commits a transition without the
field. If the Runtime refuses that prompt, or the Turn is cancelled before the
prompt is sent, the backend commits the marker again. A transition without the
field counts as used, which includes every record of an older journal.

After a restart, the backend tries to resume an unused Session. If the Runtime
refuses, the backend opens a new Session and records no loss. It logs a warning,
and the Timeline diagnostics report the replacement. If the Runtime does
not answer in time, only that Turn fails, and the next one tries again. A Project
change also replaces an unused Session without a `lost` record. A used Session
whose resume fails becomes `ambiguous` and blocks its own Timeline only. The
next Turn sends the resume again, and a success records `live`. A
Session that `session/list` omits is not a proof of loss: the next Turn tries to
resume the Session. The backend logs a warning if the Session is used and not
active in the current Runtime process.

A `permissionDecision` holds the correlation ID, the `clientTurnID`, the word
`decision` and the flag `approved`. From 0.7.0 it can also hold `toolCallID`,
the Runtime's ID of the tool call, and `optionID` and `optionKind` of the option
that was chosen. All three are optional, and a record of an older Node has none.
The Node leaves `toolCallID` out when the Runtime gave none. A record of a
decision that chose no option has no `optionID` and no `optionKind`. The `decision`
is `approved`, `denied`, `unavailable`, or `selected` for an option of a kind that
Gnostic does not know, with `approved: false`. The record holds no title and no
option name, which can repeat a command. A 0.6.0 Node ignores the three fields.
The committed fixture `timeline-permission-v1.golden.jsonl` pins them.

On explicit operator abandonment, a `sessionTransition` records `lost`
and `operatorAbandoned: true` for the ambiguous Session. The optional
marker distinguishes the operator's action from a Runtime-confirmed
loss. Older transitions omit the marker. Readers that ignore it still
retire the Session on `lost`. The original ambiguous transition, Project,
Workspace attachments and Turn history remain in the journal.

A `projectChanged` event stores the desired `Project` and retires the latest
Session projection before the old Session is closed. Recovery uses this desired
placement when no explicit Project is configured. An explicit manifest Project
takes precedence, so changing its directory starts a new Session on the same
Timeline.

When a client chooses the Project of a new Timeline, its `projectChanged` event
precedes `timelineCreated`. A journal without `timelineCreated` holds no Timeline,
so an interrupted creation cannot leave one in the wrong folder.

The shared permission coordinator syncs decisions before publishing
selection or releasing approval. The ACP reply to the Runtime checks the same
idempotent decision record. A failed journal write cancels the permission
request. Journals from `0.6.0-rc.3` and earlier can also hold decisions about
Workspace tool calls.

Session updates received while a new Session binding is being committed are
queued, then synced and forwarded in receipt order after the Session transition.
An idle update alone does not confirm prompt insertion. Without a committed
completion, recovery retains `insertionUnknown` and never dispatches that
admission again. The exception is a Turn with `recordsDispatch` and no dispatch
record: its prompt was not sent, so recovery ends it as `failed` with the reason
`promptNotSent`. It is not dispatched again either. An ACP update of the Turn
counts as a dispatch record. The Turn that a quarantine interrupted ends as
`insertionUnknown`, because records can be missing. A Turn that an intact epoch
start or admission ended before the damage keeps `promptNotSent`. A completion
with the outcome `insertionUnknown` is the same state, recorded when the
Runtime's response to the prompt was lost.

A Turn that was admitted but could not start, because the Turn event log rejected
its first record, has a completion with the outcome `failed`. Its prompt was not
sent. If the Timeline journal rejects that completion too, the Timeline is
quarantined, as after each failed append. The Turn then reads as
`insertionUnknown`, although its prompt was not sent. A later open of a whole
file reads it as `promptNotSent` when the admission has `recordsDispatch`.

The Turn event log remains a separate ledger and does not replace the Timeline
journal. It stores each prompt only as a digest, but it does contain conversation
content: the text of the answers, thoughts, plans and tool state.

A write to the Turn event log can fail, for example on a full disk (#1031). A
permission request that the log cannot store still reaches the connected clients,
and they can answer it. After a restart the log has no trace of the request. If the
last update of a Turn is missing but its outcome is stored, recovery rebuilds that
update in memory with the sequence number 2,147,483,647, which no client has seen.

When an append fails, the Node removes what it wrote. If the disk refuses the
removal too, the complete record can stay in the file although the append failed.
In the Timeline journal the failed append quarantines the Timeline, and the next
open validates the record. The Turn event log continues after the record, and the
next update gets a new sequence number.

## Recovery and replay

Opening a journal checks its records and builds the index. A Turn without an
outcome ends in memory as the next epoch start ends it: as `failed` with
`promptNotSent` when it has `recordsDispatch` and no dispatch record, and
otherwise as `insertionUnknown`. The Turn that a quarantine interrupted is the
exception: it is always `insertionUnknown`. This does not change a Turn that an
intact epoch start or admission ended before the damage.

The newline commits a record. If the final frame has no newline, it is not
committed. A reader leaves it out, and the file keeps it until the first append
of a process. That append first truncates the tail to the previous valid frame.
Before it truncates, the Node compares the size of the file with the size at the
open. When they differ, it truncates nothing and quarantines the Timeline. The
comparison does not detect every change. It relies on the lock of the state
folder, which allows one writer.

A newline-terminated frame with an invalid checksum or record quarantines the
Timeline. Gnostic keeps the file unchanged, reports the valid sequence and
reason, and rejects later writes. A reader rejects an unknown `formatVersion`.
Committed records are
validated before any torn suffix is truncated, so an unsupported or quarantined
journal remains byte-for-byte unchanged.

`replay(after:)` accepts a cursor only when its sequence and replay epoch match
one committed record. It rejects a cursor from a different epoch. Sequence
numbers do not restart when a new epoch begins.

## Memory

The records stay in the file. A Node keeps an index of each journal in memory,
and it reads a record again when a history page, a repeated Turn, a repeated
permission decision, or `replay(after:)` needs it. When a journal opens, the Node
reads the file in chunks and validates each record. It keeps the largest record
and one chunk of 256 KB in memory at most, and not the file.

The index holds the current Timeline fields and an entry of fixed size for each
Turn (80 bytes), permission decision (48 bytes), and completion that ended no
running Turn (48 bytes). It also holds each distinct reason code of a completion
once. It holds no prompt, answer, or tool output. An array
can reserve twice the size of its entries, so 100,000 Turns take 8 MB to 16 MB.
This memory grows with the number of Turns and has no limit.

A Node also keeps the history entries of the last Turn it read that has 1 MB or
more of records. The pages of that Turn then read the file once and not once for
each page. The cache holds the text of one Turn for the complete Node, until a
page needs another large Turn. A Turn has no size limit, so the cache has none.

The index depends on the positions of the records in the file. If the file does
not end where the Node left it, the Node writes nothing and quarantines the
Timeline. If a read does not find a committed record in its place, it fails. It
does not return a shorter history, and a repeated Turn does not run again. A read
does not check the completion record of a Turn, because the index holds its
outcome.

The Node logs one warning for each open journal when a read first finds a damaged
record or cannot read the file. A file that cannot be read when the journal opens
gives no such warning: the request that opens the journal fails. An open journal stays
writable until an append finds that the file has another size, or until the Node
restarts and validates all records.

## History read

`me.atkn.gnostic.timeline.history` folds pages from the committed records. It
stores nothing and appends nothing. A Turn owns the records from its admission up
to its completion, the next admission, or the next epoch start, whichever comes
first. A Turn that ends without a completion has the outcome `insertionUnknown`,
or `failed` with `promptNotSent` under the rule of
[recovery](#recovery-and-replay).
The last Turn of a writable journal is running while it has no completion, and
only its prompt is returned. A Turn that the file had without a completion when
the journal opened is not running.

A history cursor holds the epoch and sequence of the Turn's admission record and
the number of the entry in the Turn. A cursor after the prompt also holds how the
Turn ended and the sequence there, because a journal restored from a copy made
during the Turn has the same admission and less text. When a
restarted Node recovers more of a Turn that a quarantine cut off, the Turn ends at
a later sequence, so its old cursors fail too. Text splits at a fixed size that does not
follow the wire limit, because a cursor counts the pieces. A change to the split
size or to the records a Turn owns needs a new cursor version.

## Format version 1 before release

Format version 1 is not yet released. Gnostic changed the Turn admission digest
from FNV-1a over the message to the SHA-256 form above, and it replaced the
`legacy-text-v1` version tag with the ACP version tag, without a version bump.
The frame and the payload fields did not change. A journal that an earlier
development build wrote fails the digest check when Gnostic opens it, so the
Timeline is quarantined and nothing is rewritten. Discard such a journal.
After the first release, a digest change needs a new format version and a
migration.

Before release, Gnostic also changed what an ACP update record holds. It
stored the update as a JSON object that it rebuilt from a typed value, which
dropped fields and dropped a known kind that did not fit its type. Then it
stored a decoded JSON value, which changed number text and could not be encoded
again at great depth. It now stores the text of the received frame. The record
layout and the format version did not change. A journal that an earlier
development build wrote still opens and replays in its stored shape.

## Schema changes

`formatVersion` is the only version of stored data. The protocol major versions
the network contract and not a file, so a new protocol major does not change what
a Node can read. A writer still stores the `protocolMajor` number `3`, a constant
of the format. A 0.6.0 binary requires that number, so it can read the field in a
file that a later major wrote.

Readers support only the format versions they name. Do not reinterpret an
unknown version or silently rewrite the source file. A migration must read the
old journal, write a separate new-version journal, and validate the new journal
before replacing or retiring the source. Keep the source until validation
passes.
