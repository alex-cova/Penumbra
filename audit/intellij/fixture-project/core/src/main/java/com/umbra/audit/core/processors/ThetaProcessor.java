package com.umbra.audit.core.processors;

import com.umbra.audit.api.Widget;
import com.umbra.audit.api.WidgetProcessor;

public final class ThetaProcessor implements WidgetProcessor {
    @Override
    public Widget apply/*CARET:theta-apply*/(Widget input) {
        return new Widget(input.id() + "-theta", input.label(), input.weight() + 1);
    }
}
