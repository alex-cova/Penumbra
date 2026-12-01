package com.umbra.audit.core.extract;

import com.umbra.audit.api.Widget;

public final class LongReport {
    public String report(Widget widget) {
        StringBuilder builder = new StringBuilder();
        // EXTRACT:report
        builder.append(widget.id());
        builder.append('|');
        builder.append(widget.label());
        builder.append('|');
        builder.append(widget.weight());
        builder.append('|');
        builder.append(widget.tag());
        builder.append('|');
        builder.append(widget.region());
        builder.append('|');
        builder.append(widget.owner());
        builder.append('|');
        builder.append(widget.revision());
        builder.append('|');
        builder.append(widget.channel());
        builder.append('|');
        builder.append("end");
        // EXTRACT:end
        return builder.toString();
    }
}
