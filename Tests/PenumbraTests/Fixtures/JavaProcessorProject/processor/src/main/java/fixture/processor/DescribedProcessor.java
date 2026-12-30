package fixture.processor;

import java.io.IOException;
import java.io.PrintWriter;
import java.util.Set;
import javax.annotation.processing.AbstractProcessor;
import javax.annotation.processing.RoundEnvironment;
import javax.annotation.processing.SupportedOptions;
import javax.lang.model.SourceVersion;
import javax.lang.model.element.Element;
import javax.lang.model.element.TypeElement;
import javax.tools.JavaFileObject;

@SupportedOptions("fixture.suffix")
public class DescribedProcessor extends AbstractProcessor {
    @Override
    public Set<String> getSupportedAnnotationTypes() {
        return Set.of(Described.class.getCanonicalName());
    }

    @Override
    public SourceVersion getSupportedSourceVersion() {
        return SourceVersion.latestSupported();
    }

    @Override
    public boolean process(Set<? extends TypeElement> annotations, RoundEnvironment round) {
        String suffix = processingEnv.getOptions().getOrDefault("fixture.suffix", "Description");
        for (Element element : round.getElementsAnnotatedWith(Described.class)) {
            TypeElement type = (TypeElement) element;
            String name = type.getSimpleName() + suffix;
            String packageName = processingEnv.getElementUtils().getPackageOf(type).getQualifiedName().toString();
            try {
                JavaFileObject file = processingEnv.getFiler().createSourceFile(packageName + "." + name, type);
                try (PrintWriter out = new PrintWriter(file.openWriter())) {
                    out.println("package " + packageName + ";");
                    out.println("public final class " + name + " {");
                    out.println("    public static String text() { return \"" + type.getSimpleName() + "\"; }");
                    out.println("}");
                }
            } catch (IOException error) {
                throw new IllegalStateException(error);
            }
        }
        return true;
    }
}
