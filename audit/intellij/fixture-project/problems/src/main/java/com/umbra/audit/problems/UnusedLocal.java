
package com.umbra.audit.problems;

public final class UnusedLocal {
    public int value() {
        int unused/*CARET:unused-local*/ = 1;
        return 2;
    }
}
