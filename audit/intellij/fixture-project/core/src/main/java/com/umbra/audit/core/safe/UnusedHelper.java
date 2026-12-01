package com.umbra.audit.core.safe;

public final class UnusedHelper {
    public static int answer/*CARET:safe-unused*/() {
        return 42;
    }
}
