
package com.umbra.audit.problems;

public final class MissingImport {
    public Object needsImport() {
        return new Widget/*CARET:missing-import*/("a", "b", 1);
    }
}
