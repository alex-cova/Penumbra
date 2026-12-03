
package com.umbra.audit.problems;

public final class NullableLibrary {
    public static String maybe(int n) {
        if (n > 0) {
            return null;
        }
        return "a";
    }
}
