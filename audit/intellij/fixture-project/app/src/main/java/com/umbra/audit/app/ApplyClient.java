package com.umbra.audit.app;

import com.umbra.audit.api.Widget;
import com.umbra.audit.api.WidgetProcessor;

public final class ApplyClient {
    public Widget run(WidgetProcessor processor, Widget widget) {
        return processor.apply/*CARET:call-apply*/(widget);
    }
}
