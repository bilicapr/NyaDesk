package com.nyadesk.android

import java.io.File
import javax.xml.parsers.DocumentBuilderFactory
import org.junit.Assert.assertEquals
import org.junit.Test
import org.w3c.dom.Element

class LocaleCatalogTest {
    private val resources = File("src/main/res")
    private val placeholders = Regex("%[1-9][0-9]*\\$[ds]")

    private fun elements(path: String, tag: String): List<Element> {
        val xml = DocumentBuilderFactory.newInstance().newDocumentBuilder().parse(File(resources, path))
        val nodes = xml.getElementsByTagName(tag)
        return (0 until nodes.length).map { nodes.item(it) as Element }
    }

    private fun catalog(folder: String) = elements("$folder/strings.xml", "string")
        .filterNot { it.getAttribute("translatable") == "false" }
        .associate { it.getAttribute("name") to placeholders.findAll(it.textContent).map { m -> m.value }.sorted().toList() }

    @Test
    fun everySupportedLocaleHasTheSameStringsAndFormatArguments() {
        val folders = mapOf("en" to "values", "zh-Hans" to "values-b+zh+Hans", "zh-Hant" to "values-b+zh+Hant", "ja" to "values-ja")
        assertEquals(folders.keys, AppLanguage.choices.map { it.first }.toSet())
        assertEquals(folders.keys, elements("xml/locales_config.xml", "locale").map { it.getAttribute("android:name") }.toSet())
        val expected = catalog("values")
        folders.values.forEach { assertEquals(it, expected, catalog(it)) }
    }
}
