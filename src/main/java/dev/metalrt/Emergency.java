package dev.metalrt;

/**
 * The automatic emergency trigger, kept free of Minecraft so it can be checked alone:
 * java -ea -cp build/classes/java/main dev.metalrt.Emergency
 * The manual switch is the "emergency" setting; nothing here ever writes it.
 */
final class Emergency {
    /** An overload this soon after an automatic recovery means recovering caused it: stay on. */
    private static final double RELAPSE = 120;

    boolean engaged, latched;
    private boolean dismissed;
    private double overFor, calmFor, sinceRecovery = RELAPSE;

    /** One measurement covering dt seconds. overload and calm are both false in the band between the thresholds. */
    void step(double dt, boolean overload, boolean calm, int sustain, int recover) {
        if (engaged) {
            calmFor = calm ? calmFor + dt : 0;
            if (!latched && calmFor >= recover) {
                engaged = false;
                sinceRecovery = overFor = 0;
            }
            return;
        }
        sinceRecovery += dt;
        if (dismissed) { // the user switched it off: not again until the load has really gone
            dismissed = !calm;
            return;
        }
        overFor = overload ? overFor + dt : 0;
        if (overFor >= sustain) {
            engaged = true;
            latched = sinceRecovery < RELAPSE;
            calmFor = 0;
        }
    }

    /** The user turned it off. */
    void dismiss() {
        reset();
        dismissed = true;
    }

    /** The automatic trigger was switched off. */
    void reset() {
        dismissed = engaged = latched = false;
        overFor = calmFor = 0;
        sinceRecovery = RELAPSE;
    }

    public static void main(String[] args) {
        var e = new Emergency();
        e.step(1, true, false, 5, 30);
        e.step(1, false, true, 5, 30);
        for (int i = 0; i < 4; i++) e.step(1, true, false, 5, 30);
        assert !e.engaged : "a spike or a short burst must not trigger";
        e.step(1, true, false, 5, 30);
        assert e.engaged && !e.latched : "sustained overload triggers";
        for (int i = 0; i < 29; i++) e.step(1, false, true, 5, 30);
        e.step(1, false, false, 5, 30);
        assert e.engaged : "the band between thresholds restarts the recovery";
        for (int i = 0; i < 30; i++) e.step(1, false, true, 5, 30);
        assert !e.engaged : "sustained calm recovers";
        for (int i = 0; i < 5; i++) e.step(1, true, false, 5, 30);
        for (int i = 0; i < 300; i++) e.step(1, false, true, 5, 30);
        assert e.engaged && e.latched : "a relapse stays on";
        e.dismiss();
        for (int i = 0; i < 30; i++) e.step(1, true, false, 5, 30);
        assert !e.engaged : "switched off by the user stays off while the load lasts";
        e.step(1, false, true, 5, 30);
        for (int i = 0; i < 5; i++) e.step(1, true, false, 5, 30);
        assert e.engaged : "armed again after calm";
        e.reset();
        e.dismiss(); // manual mode switched off while the load lasts
        for (int i = 0; i < 30; i++) e.step(1, true, false, 5, 30);
        assert !e.engaged : "not switched straight back on after manual off";
        System.out.println("Emergency: ok");
    }
}
