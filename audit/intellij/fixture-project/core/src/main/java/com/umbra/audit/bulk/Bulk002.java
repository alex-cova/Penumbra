package com.umbra.audit.bulk;

import com.umbra.audit.api.Widget;

public final class Bulk002 {
    private final Widget widget;

    public Bulk002(Widget widget) {
        this.widget = widget;
    }

    public Widget widget() {
        return widget;
    }

    public int weight() {
        return 2;
    }
}
