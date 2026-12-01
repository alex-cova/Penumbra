package com.umbra.audit.app.callers;

import com.umbra.audit.core.pipeline.Pipeline;

public final class Caller07 {
    public String run() {
        return new Pipeline().stage("item-07");
    }
}
