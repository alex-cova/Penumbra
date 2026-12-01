
package com.umbra.audit.problems;

public final class AlwaysTrue {
    public int value() {
        boolean ready = true;
        if (ready/*CARET:always-true*/) {
            return 1;
        }
        return 0;
    }
}
