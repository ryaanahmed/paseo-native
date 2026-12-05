# Follow at the end of a long wheel scroll

The December 5 trace establishes a jump away from the bottom while follow was on. It samples once per wheel step, so it cannot tell us where the rest decision ran within the last step. Offscreen Mac tests reproduced the return to follow and an intermediate offset exactly one wheel step from the failure. They did not reproduce the final gap. Whether a person can reach that gap remains open.

## What moved

The failing session had 30,000 rows. On steps down 35–38, both scroll systems put the reader at the bottom. SwiftUI reported offset 17,952, height 18,484 and viewport 532, a gap of zero. AppKit’s raw gap of −168 omitted the 168-point composer inset. On down 39 the chip disappeared, the inset shrank to 144 and the viewport grew to 556. The offset fell 8,881 points to 9,071. With the inset included, the gap was 8,857 points. The log ended there. It cannot show whether follow corrected the position later.

The range of mounted items never changed in that run. The edge check can start an extension 64 ms after scroll end, but the hold requires a window change. The fixture also made no append, key request, jump to latest or restore during the descent. The chip disappeared because the scroll-rest decision set follow. A rest at 9,071 in the final geometry would reject follow if its remembered bottom offset were 17,952. A rest at 17,952 in the preceding geometry would accept it directly.

Accepting follow hides the chip, switches the size-change anchor to the bottom when the gesture is over, and enables the follow task for the current revision. The rest handler itself issues no scroll. The task waits 16 ms before its first check and can request a bottom-marker or clip scroll if the distances disagree with a held bottom. The original log contains no decisions from that task.

## What the offscreen tests separated

Seven diagnostic invocations used the long-session fixture. In the first two, the upward wheel sequence never turned follow off, so those runs did not exercise the return. Pausing after the first upward step let its rest finish. From there both the phaseless wheel and an explicit begin/change/end sequence produced the following measurements, in this order:

| Event | Offset | Document | Visible height | Gap |
|---|---:|---:|---:|---:|
| Rest accepts follow with the chip visible | 17,952 | 18,484 | 532 | 0 |
| Chip disappears | 17,928 | 18,484 | 556 | 0 |
| Lazy layout revises its height | 8,571 | 9,127 | 556 | 0 |
| Layout settles | 8,503 | 9,059 | 556 | 0 |

Both follow checks reported zero distance and held. No corrective scroll or extension produced that offset change. A large change in absolute offset can therefore come from the lazy layout keeping the bottom visible. A log that only samples the document before and after a wheel step can miss the intervening estimates.

The historical offset equals 8,571 + 500, exactly one downward wheel step from the intermediate estimate. That suggests a wheel step used the shorter layout’s offset while the taller document was in effect. The experiment did not observe that combination. A phaseless step delivered as soon as the test regained control, including one queued on the first short geometry callback, found the document already settled at 9,059. An explicit new gesture there reached 9,003, 500 points beyond the short document’s bottom offset, then bounced back to 8,503. The height stayed 9,059.

The return to follow and the intermediate estimate are reachable with phased input. Neither requires a phaseless wheel. The missing observation is an offset from the short layout surviving in the 18,484-point document. There is no evidence to classify that last transition as test-only or to change the follow predicate, landing or correction policy.
