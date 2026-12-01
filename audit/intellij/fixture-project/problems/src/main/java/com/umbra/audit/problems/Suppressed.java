
package com.umbra.audit.problems;

public final class Suppressed {
    public int value() {
        //noinspection unused-local-variable
        int silenced = 1;
        return 2;
    }
}
