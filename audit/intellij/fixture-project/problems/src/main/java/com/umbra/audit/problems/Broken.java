
package com.umbra.audit.problems;

import com.umbra.audit.api.Widget;

public final class Broken {
    public void members(Widget widget) {
        widget./*CARET:broken-members*/
        @@@
    }

    public void stillImports() {
    }

    public int stillAnalysed() {
        String label = null;
        return label.length();
    }
}
