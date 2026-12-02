
package com.umbra.audit.problems;

public final class FlowFacts {
    private String cached;

    private String find(String key) {
        if (key.isEmpty()) {
            return null;
        }
        return key.trim();
    }

    public int viaReturn() {
        return find("a").length();
    }

    public int viaField() {
        cached = null;
        return cached.length();
    }

    public int afterCall() {
        cached = null;
        refresh();
        return cached.length();
    }

    public int afterCallChecked() {
        refresh();
        if (cached == null) {
            return 0;
        }
        return cached.length();
    }

    private void refresh() {
        cached = "x";
    }
}
