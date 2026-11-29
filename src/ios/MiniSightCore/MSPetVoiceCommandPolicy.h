#pragma once
#include <stdbool.h>
/* Only a successful final, from an explicit local command and an empty pre-mic
 * draft, can cross the action boundary. Partial/failed speech stays non-action. */
static inline bool MSPetVoiceCommandMayDispatch(bool finished, bool final,
 bool failed, bool emptyPriorDraft, bool localCommand, bool visible, bool busy) {
 return finished && final && !failed && emptyPriorDraft && localCommand && visible && !busy;
}
