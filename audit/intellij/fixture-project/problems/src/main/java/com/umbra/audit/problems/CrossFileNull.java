
package com.umbra.audit.problems;

public final class CrossFileNull {
    public int direct(int n) {
        return NullableLibrary.maybe(n).length();
    }

    public int guarded(int n) {
        String value = NullableLibrary.maybe(n);
        if (value == null) {
            return 0;
        }
        return value.length();
    }
}
