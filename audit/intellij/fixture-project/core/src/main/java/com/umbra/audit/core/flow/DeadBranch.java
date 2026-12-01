package com.umbra.audit.core.flow;

public final class DeadBranch {
    public int value() {
        if (false) {
            return 1;
        }
        boolean ready = true;
        if (ready) {
            return 2;
        }
        return 3;
    }

    public int unusedLocal() {
        int unused = 1;
        return 2;
    }
}
