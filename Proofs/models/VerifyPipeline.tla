---- MODULE VerifyPipeline ----
VARIABLES checked, proved, failed, status
Init == checked = 0 /\ proved = 0 /\ failed = 0 /\ status = 0
PassFn ==
    /\ checked < 4
    /\ checked' = checked + 1
    /\ proved' = proved + 1
    /\ failed' = failed
    /\ status' = status
FailFn ==
    /\ checked < 4
    /\ checked' = checked + 1
    /\ proved' = proved
    /\ failed' = failed + 1
    /\ status' = 2
Done ==
    /\ checked = 4
    /\ UNCHANGED << checked, proved, failed, status >>
Next == PassFn \/ FailFn \/ Done
Safe ==
    /\ checked >= 0
    /\ checked <= 4
    /\ proved >= 0
    /\ failed >= 0
    /\ proved + failed = checked
    /\ (failed > 0 => status = 2)
    /\ (failed = 0 => status = 0)
====
