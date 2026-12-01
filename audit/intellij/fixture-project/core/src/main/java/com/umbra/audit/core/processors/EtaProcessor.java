package com.umbra.audit.core.processors;

import com.umbra.audit.api.Widget;
import com.umbra.audit.api.WidgetProcessor;

public final class EtaProcessor implements WidgetProcessor {
    @Override
    public Widget apply/*CARET:eta-apply*/(Widget input) {
        return new Widget(input.id() + "-eta", input.label(), input.weight() + 1);
    }
}
