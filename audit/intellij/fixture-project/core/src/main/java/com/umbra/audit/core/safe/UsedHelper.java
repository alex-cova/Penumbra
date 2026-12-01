package com.umbra.audit.core.safe;

public final class UsedHelper {
    public static int answer/*CARET:safe-used*/() {
        return 7;
    }
}
