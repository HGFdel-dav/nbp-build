#ifndef MS_PHONE_ACTION_GUARD_H
#define MS_PHONE_ACTION_GUARD_H
/* Used by the native action path, not a simulated WDA driver. */
typedef enum { MSPhoneActionStop=0, MSPhoneActionConfirm=1, MSPhoneActionExecute=2 } MSPhoneActionDecision;
static inline MSPhoneActionDecision MSPhoneActionGate(int current, int fresh, int secret,
                                                      int highRisk, int approved) {
    if (!current || !fresh || secret) return MSPhoneActionStop;
    if (highRisk && !approved) return MSPhoneActionConfirm;
    return MSPhoneActionExecute;
}
#endif
