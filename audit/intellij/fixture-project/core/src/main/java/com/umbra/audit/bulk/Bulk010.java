package com.umbra.audit.bulk;

import com.umbra.audit.api.Widget;

public final class Bulk010 {
    private final Widget widget;

    public Bulk010(Widget widget) {
        this.widget = widget;
    }

    public Widget widget() {
        return widget;
    }

    public int weight() {
        return 10;
    }
}
