package com.umbra.audit.core.inline;

public final class InlineSample {
    public int sum() {
        int value/*CARET:inline-var*/ = 2 + 3;
        return value;
    }

    public int twice(int n) {
        return doubleIt/*CARET:inline-method*/(n);
    }

    private int doubleIt(int n) {
        return n * 2;
    }
}
