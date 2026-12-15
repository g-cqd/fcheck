; id: wideningDeltaBits
; claim: formal contract and trap-freedom proof for SpecType.wideningDeltaBits(fromBits:toBits:)
; expect: sat unsat unsat unsat unsat unsat
(set-logic QF_BV)
(declare-const |fromBits| (_ BitVec 64))
(declare-const |toBits| (_ BitVec 64))

; obligation: wideningDeltaBits_non_vacuity (preconditions of `SpecType.wideningDeltaBits(fromBits:toBits:)` are satisfiable (non-vacuous))
(push)
(assert (and (bvsge |fromBits| (_ bv8 64)) (bvsge |toBits| |fromBits|) (bvsle |toBits| (_ bv64 64))))
(check-sat)
(pop)

; obligation: wideningDeltaBits_trap-freedom_1 (checked `-` does not overflow)
(push)
(assert (and (and (bvsge |fromBits| (_ bv8 64)) (bvsge |toBits| |fromBits|) (bvsle |toBits| (_ bv64 64))) (not (= (bvsub ((_ sign_extend 1) |toBits|) ((_ sign_extend 1) |fromBits|)) ((_ sign_extend 1) ((_ extract 63 0) (bvsub ((_ sign_extend 1) |toBits|) ((_ sign_extend 1) |fromBits|))))))))
(check-sat)
(pop)

; obligation: wideningDeltaBits_ensures_1 (postcondition `result >= 0` holds on all exit paths)
(push)
(assert (and (and (bvsge |fromBits| (_ bv8 64)) (bvsge |toBits| |fromBits|) (bvsle |toBits| (_ bv64 64))) (not (bvsge (bvsub |toBits| |fromBits|) (_ bv0 64)))))
(check-sat)
(pop)

; obligation: wideningDeltaBits_ensures_2 (postcondition `result <= 56` holds on all exit paths)
(push)
(assert (and (and (bvsge |fromBits| (_ bv8 64)) (bvsge |toBits| |fromBits|) (bvsle |toBits| (_ bv64 64))) (not (bvsle (bvsub |toBits| |fromBits|) (_ bv56 64)))))
(check-sat)
(pop)

; obligation: wideningDeltaBits_ensures_3 (postcondition `fromBits + result == toBits` holds on all exit paths)
(push)
(assert (and (and (bvsge |fromBits| (_ bv8 64)) (bvsge |toBits| |fromBits|) (bvsle |toBits| (_ bv64 64))) (not (= (bvadd |fromBits| (bvsub |toBits| |fromBits|)) |toBits|))))
(check-sat)
(pop)

; obligation: wideningDeltaBits_trap-freedom_2 (checked `+` does not overflow)
(push)
(assert (and (and (bvsge |fromBits| (_ bv8 64)) (bvsge |toBits| |fromBits|) (bvsle |toBits| (_ bv64 64))) (not (= (bvadd ((_ sign_extend 1) |fromBits|) ((_ sign_extend 1) (bvsub |toBits| |fromBits|))) ((_ sign_extend 1) ((_ extract 63 0) (bvadd ((_ sign_extend 1) |fromBits|) ((_ sign_extend 1) (bvsub |toBits| |fromBits|)))))))))
(check-sat)
(pop)
