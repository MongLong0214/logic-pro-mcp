"""LPM_OWNER_AWAY=1 (owner explicitly away; CTO 12-18): treat the HID idle requirement as met, because the only input is our own lanes'
synthetic events. Lock, competing_now(), empty-host and focus checks are untouched. Unset the variable to restore the 122 s idle wait."""
import os
def apply():
    if os.environ.get('LPM_OWNER_AWAY')=='1':
        from Scripts.score_rebuild import logic
        logic.idle=lambda:10**6
        return True
    return False
